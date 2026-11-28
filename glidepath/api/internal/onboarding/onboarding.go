// Package onboarding is glidepath-api's platform-admin write that redelivers the platform's onboarding files to an app
// (docs/admin/api.md#resync-the-onboarding-files, docs/admin/onboarding-mechanics.md "Resync through a PR"): change-aware release
// gates CG-10, option (a) of the plan's section 12.1.
//
// A resync used to be a push of a `# resync` line straight to the app repo's main, which Clearance counts as unvouched. This
// starts the app's own `resync-onboarding` TriggerTemplate instead (glidepath-app renders it into the -cicd namespace): the
// catalog's `resync-pr` Pipeline opens a pull request on the app repo that changes one line of cicd.yaml,
// `# glidepath-resync: <version>`. A person merges it, and the merge fires the app's existing onboarding-resync trigger, which
// delivers the .tekton/ files as a pull request on the app repo and on its gitops repo. Nothing here pushes, merges or opens a
// pull request: the API's GitHub token reads only, and the Pipeline uses the platform's GitHub App.
//
// Idempotency is the re-run's (internal/pipelineruns): the run's name derives from the caller's Idempotency-Key, the app and the
// version, so a retry from either replica hits AlreadyExists and is answered as a replay.
package onboarding

import (
	"context"
	"fmt"
	"regexp"
	"strings"

	"github.com/glidepath/api/internal/apps"
	"github.com/glidepath/api/internal/environments"
	"github.com/glidepath/api/internal/pipelineruns"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

// Template is the TriggerTemplate glidepath-app renders into every app's -cicd namespace.
const Template = "resync-onboarding"

// MaxFleet is the most apps one fleet call resyncs: a bound, not a quota (each is a PipelineRun and a PR).
const MaxFleet = 100

// VersionRE is what a stamp may be: it becomes a branch name, a commit message and one comment line of cicd.yaml.
var VersionRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$`)

// Client starts resyncs.
type Client struct {
	Owner string // the GitHub owner of every app repo (the chart's githubOwner)
	// Version is the catalog version a request without one stamps (the chart's catalogVersion); "" makes a version required.
	Version   string
	Templates environments.Templates
	Runs      pipelineruns.Store
}

// Result is one app's resync.
type Result struct {
	App         string         `json:"app"`
	Repo        string         `json:"repo,omitempty"`
	Version     string         `json:"version"`
	PipelineRun string         `json:"pipelineRun,omitempty"`
	Replayed    bool           `json:"replayed,omitempty"`
	DryRun      bool           `json:"dryRun,omitempty"`
	Error       string         `json:"error,omitempty"`
	Object      map[string]any `json:"object,omitempty"`
}

// Stamp is the one line the pull request writes into cicd.yaml.
func Stamp(version string) string { return "# glidepath-resync: " + version }

// ResolveVersion is the request's version, else the configured catalog version.
func (c *Client) ResolveVersion(requested string) (string, error) {
	v := strings.TrimSpace(requested)
	if v == "" {
		v = c.Version
	}
	if v == "" {
		return "", environments.Invalid{What: `"version" is required: this glidepath-api has no catalog version configured`}
	}
	if !VersionRE.MatchString(v) {
		return "", environments.Invalid{What: fmt.Sprintf("version %q is not a plain label: letters, digits and . _ + - only, at most 64 characters", v)}
	}
	return v, nil
}

// repoOf is the repository whose cicd.yaml is stamped: the app repo, or an InfraService's gitops-infra repo (its cicd.yaml's home).
func repoOf(app *apps.App) string { return environments.ReposOf(app).Config }

// KeyHash is the run's identity: the app, the version and the caller's key.
func KeyHash(app, version, key string) string {
	return pipelineruns.KeyHash(app, "onboarding-resync/"+version, key)
}

// RunName is "resync-<app>-<hash>", cut to a PipelineRun name's 63 characters with the hash kept whole.
func RunName(app, keyHash string) string {
	h := keyHash[:8]
	room := 63 - len("resync--") - len(h)
	if len(app) > room {
		app = app[:room]
	}
	return "resync-" + strings.Trim(app, "-") + "-" + h
}

// Resync starts the resync run for one app, once per key.
func (c *Client) Resync(ctx context.Context, app *apps.App, version, initiator, key string, dryRun bool) (*Result, error) {
	keyHash := KeyHash(app.Name, version, key)
	r := &Result{App: app.Name, Repo: c.Owner + "/" + repoOf(app), Version: version}
	t, err := c.Templates.Get(ctx, app.Namespace, Template)
	if apierrors.IsNotFound(err) || apierrors.IsForbidden(err) {
		return nil, environments.Refused{What: fmt.Sprintf("%s has no '%s' TriggerTemplate yet (rendered by glidepath-app): %v", app.Namespace, Template, err),
			Hint: "upgrade the app's glidepath-app (helm upgrade) so it renders the template, then ask again"}
	}
	if err != nil {
		return nil, err
	}
	res, _, _ := unstructured.NestedSlice(t, "spec", "resourcetemplates")
	var resource map[string]any
	if len(res) > 0 {
		resource, _ = res[0].(map[string]any)
	}
	if resource == nil || resource["kind"] != "PipelineRun" {
		return nil, environments.Refused{What: fmt.Sprintf("%s/%s does not describe a PipelineRun", app.Namespace, Template)}
	}
	name := RunName(app.Name, keyHash)
	out, err := environments.Instantiate(resource, map[string]string{
		"pipeline-run-name": name, "git-url": "https://github.com/" + r.Repo, "version": version, "initiator": initiator,
	}, Template)
	if err != nil {
		return nil, err
	}
	run := out.(map[string]any)
	meta, _ := run["metadata"].(map[string]any)
	if meta == nil {
		meta = map[string]any{}
	}
	meta["namespace"] = app.Namespace
	meta["name"] = name
	ann, _ := meta["annotations"].(map[string]any)
	if ann == nil {
		ann = map[string]any{}
	}
	ann[pipelineruns.AnnotationKeyHash] = keyHash
	meta["annotations"] = ann
	run["metadata"] = meta

	err = c.Runs.Create(ctx, app.Namespace, run, dryRun)
	switch {
	case apierrors.IsAlreadyExists(err):
		found, gerr := c.Runs.Get(ctx, app.Namespace, name)
		if apierrors.IsNotFound(gerr) {
			return nil, pipelineruns.Conflict{What: fmt.Sprintf("PipelineRun %s existed and is now gone; retry with a new Idempotency-Key", name)}
		}
		if gerr != nil {
			return nil, gerr
		}
		a, _, _ := unstructured.NestedStringMap(found, "metadata", "annotations")
		if a[pipelineruns.AnnotationKeyHash] != keyHash {
			return nil, pipelineruns.Conflict{What: fmt.Sprintf("PipelineRun %s exists and is not this resync's run for this Idempotency-Key", name)}
		}
		r.PipelineRun, r.Replayed, r.DryRun = name, true, dryRun
		if dryRun {
			r.Object = found
		}
		return r, nil
	case apierrors.IsForbidden(err) || apierrors.IsInvalid(err) || apierrors.IsBadRequest(err):
		return nil, pipelineruns.Refused{Err: err}
	case err != nil:
		return nil, err
	}
	r.PipelineRun, r.DryRun = name, dryRun
	if dryRun {
		r.Object = run
	}
	return r, nil
}
