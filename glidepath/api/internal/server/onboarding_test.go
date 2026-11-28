package server

// Resync of the onboarding files (docs/admin/api.md#resync-the-onboarding-files): the one-app and fleet forms, authorization (a
// platform-admin verb), idempotency, version handling, a missing template, an infra app's repository, and that the API itself
// writes nothing but the PipelineRun.

import (
	"context"
	"strings"
	"testing"

	"github.com/glidepath/api/internal/environments"
	"github.com/glidepath/api/internal/onboarding"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

type resyncTemplates struct{ missing map[string]bool }

func (r resyncTemplates) Get(_ context.Context, ns, name string) (map[string]any, error) {
	if name != onboarding.Template || r.missing[ns] {
		return nil, apierrors.NewNotFound(environments.TemplateGVR.GroupResource(), name)
	}
	return copyObj(map[string]any{"apiVersion": "triggers.tekton.dev/v1beta1", "kind": "TriggerTemplate",
		"spec": map[string]any{"resourcetemplates": []any{map[string]any{
			"apiVersion": "tekton.dev/v1", "kind": "PipelineRun",
			"metadata": map[string]any{"name": "$(tt.params.pipeline-run-name)",
				"labels":      map[string]any{"hangar.io/flow": "resync"},
				"annotations": map[string]any{"hangar.io/initiator": "$(tt.params.initiator)"}},
			"spec": map[string]any{
				"pipelineRef": map[string]any{"resolver": "cluster", "params": []any{
					map[string]any{"name": "kind", "value": "pipeline"}, map[string]any{"name": "name", "value": "resync-pr"},
					map[string]any{"name": "namespace", "value": "platform-catalog"}}},
				"params": []any{
					map[string]any{"name": "git-url", "value": "$(tt.params.git-url)"},
					map[string]any{"name": "version", "value": "$(tt.params.version)"},
					map[string]any{"name": "initiator", "value": "$(tt.params.initiator)"}},
				"taskRunTemplate": map[string]any{"serviceAccountName": "pipeline-runner"},
			}}}}}), nil
}

var onboardingAdmin = map[string]bool{
	"admin resync onboarding app-shop-cicd": true, "admin resync onboarding app-other-cicd": true, "admin resync onboarding infra-mesh-cicd": true,
	"admin resync onboarding ":    true, // cluster-wide, for the fleet form
	"op rerun runs app-shop-cicd": true, "rel promote environments app-shop-cicd": true, "reader list runs app-shop-cicd": true,
}

func withResync(t *testing.T, missing ...string) (*Server, *fakeStore, *strings.Builder) {
	s, store, logs := withRuns(t, onboardingAdmin)
	m := map[string]bool{}
	for _, ns := range missing {
		m[ns] = true
	}
	s.Onboarding = &onboarding.Client{Owner: "jfillman", Version: "0.16.0", Templates: resyncTemplates{m}, Runs: store}
	for _, ns := range []string{"app-other-cicd", "infra-mesh-cicd", "app-bare-cicd", "kube-system"} {
		s.Apps.CS.CoreV1().Namespaces().Create(context.Background(), &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}}, metav1.CreateOptions{})
	}
	return s, store, logs
}

func TestResyncOneApp(t *testing.T) {
	s, store, logs := withResync(t)
	st, out, body := postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "k1"), ``)
	if st != 201 || out["version"] != "0.16.0" || out["repo"] != "jfillman/shop" || out["replayed"] != nil {
		t.Fatalf("resync: %d %s", st, body)
	}
	name := out["pipelineRun"].(string)
	run := store.objs[name]
	if !strings.HasPrefix(name, "resync-shop-") || run == nil {
		t.Fatalf("run %q: %v", name, store.objs)
	}
	for p, v := range map[string]string{"git-url": "https://github.com/jfillman/shop", "version": "0.16.0", "initiator": "admin"} {
		if param(run, p) != v {
			t.Errorf("param %s = %v, want %s", p, param(run, p), v)
		}
	}
	if len(store.actions) != 1 || store.actions[0].verb != "create" {
		t.Errorf("the API did more than create the run: %v", store.actions)
	}
	if !strings.Contains(logs.String(), `"version":"0.16.0"`) {
		t.Errorf("audit line lacks the version: %s", logs)
	}
	// The same key again is a replay (200, nothing created); a new key is a new run only for another version.
	st, out, body = postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "k1"), ``)
	if st != 200 || out["replayed"] != true || out["pipelineRun"] != name {
		t.Fatalf("replay: %d %s", st, body)
	}
	st, out, _ = postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "k2"), `{"version":"0.17.0"}`)
	if st != 201 || out["version"] != "0.17.0" || out["pipelineRun"] == name {
		t.Fatalf("second version: %d %v", st, out)
	}
}

func TestResyncDryRunCreatesNothing(t *testing.T) {
	s, store, _ := withResync(t)
	h := hdr("admin", "k1")
	h["X-Glidepath-Dry-Run"] = "true"
	st, out, body := postJSON(t, s, "/v1/apps/shop/onboarding/resync", h, ``)
	if st != 200 || out["dryRun"] != true || out["object"] == nil {
		t.Fatalf("dry run: %d %s", st, body)
	}
	if _, ok := store.objs[out["pipelineRun"].(string)]; ok {
		t.Fatal("a dry run persisted the run")
	}
}

func TestResyncAuthorizationAndRequestRules(t *testing.T) {
	s, store, _ := withResync(t)
	for name, c := range map[string]struct {
		user, body, path string
		status           int
		rule             string
	}{
		"an operator is not a platform admin":    {"op", ``, "/v1/apps/shop/onboarding/resync", 403, "GP-AUTHZ-001"},
		"a releaser is not a platform admin":     {"rel", ``, "/v1/apps/shop/onboarding/resync", 403, "GP-AUTHZ-001"},
		"a reader is not a platform admin":       {"reader", ``, "/v1/apps/shop/onboarding/resync", 403, "GP-AUTHZ-001"},
		"a version that is not a plain label":    {"admin", `{"version":"x; rm -rf /"}`, "/v1/apps/shop/onboarding/resync", 400, ""},
		"a version with a slash (a branch path)": {"admin", `{"version":"a/b"}`, "/v1/apps/shop/onboarding/resync", 400, ""},
		"the fleet's apps list on the app form":  {"admin", `{"apps":["other"]}`, "/v1/apps/shop/onboarding/resync", 400, ""},
		"an unknown app":                         {"admin", ``, "/v1/apps/nope/onboarding/resync", 403, ""},
		"fleet: an operator":                     {"op", ``, "/v1/onboarding/resync", 403, ""},
		"fleet: an app that does not exist":      {"admin", `{"apps":["nope"]}`, "/v1/onboarding/resync", 404, ""},
	} {
		st, out, body := postJSON(t, s, c.path, hdr(c.user, "k-"+strings.ReplaceAll(name, " ", "-")), c.body)
		if st != c.status || (c.rule != "" && out["rule"] != c.rule) {
			t.Errorf("%s: %d %s, want %d %s", name, st, body, c.status, c.rule)
		}
	}
	if st, out, _ := postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("reader", "k"), ``); st != 403 || !strings.Contains(out["hint"].(string), "onboarding-admin") {
		t.Errorf("hint for the resync verb: %v", out)
	}
	if st, _, body := postJSON(t, s, "/v1/apps/shop/onboarding/resync", map[string]string{"Authorization": "Bearer t-admin"}, ``); st != 400 {
		t.Errorf("no Idempotency-Key: %d %s", st, body)
	}
	if len(store.actions) != 0 {
		t.Errorf("a refused request still wrote: %v", store.actions)
	}
}

func TestResyncNoVersionConfigured(t *testing.T) {
	s, _, _ := withResync(t)
	s.Onboarding.Version = ""
	if st, _, body := postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "k1"), ``); st != 400 || !strings.Contains(body, "version") {
		t.Fatalf("no version: %d %s", st, body)
	}
	if st, out, _ := postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "k1"), `{"version":"2026-11-28"}`); st != 201 || out["version"] != "2026-11-28" {
		t.Fatalf("explicit version: %d %v", st, out)
	}
}

func TestResyncAppWithoutTheTemplate(t *testing.T) {
	s, store, _ := withResync(t, "app-shop-cicd")
	st, out, body := postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "k1"), ``)
	if st != 422 || !strings.Contains(body, "resync-onboarding") || out["hint"] == nil {
		t.Fatalf("missing template: %d %s", st, body)
	}
	if len(store.actions) != 0 {
		t.Fatal("created a run without a template")
	}
}

func TestResyncInfraAppStampsItsGitopsInfraRepo(t *testing.T) {
	s, store, _ := withResync(t)
	st, out, body := postJSON(t, s, "/v1/apps/mesh/onboarding/resync", hdr("admin", "k1"), ``)
	if st != 201 || out["repo"] != "jfillman/gitops-infra-mesh" {
		t.Fatalf("infra: %d %s", st, body)
	}
	if param(store.objs[out["pipelineRun"].(string)], "git-url") != "https://github.com/jfillman/gitops-infra-mesh" {
		t.Fatalf("git-url: %v", store.objs)
	}
}

func TestResyncFleet(t *testing.T) {
	s, store, _ := withResync(t, "app-bare-cicd")
	st, out, body := postJSON(t, s, "/v1/onboarding/resync", hdr("admin", "fleet-1"), `{"version":"0.16.0"}`)
	if st != 201 || out["apps"] != float64(4) || out["created"] != float64(3) || out["failed"] != float64(1) {
		t.Fatalf("fleet: %d %s", st, body)
	}
	byApp := map[string]map[string]any{}
	for _, r := range out["results"].([]any) {
		m := r.(map[string]any)
		byApp[m["app"].(string)] = m
	}
	for _, a := range []string{"shop", "other", "mesh"} {
		if byApp[a]["pipelineRun"] == nil || byApp[a]["error"] != nil {
			t.Errorf("%s: %v", a, byApp[a])
		}
	}
	if e, _ := byApp["bare"]["error"].(string); !strings.Contains(e, "resync-onboarding") {
		t.Errorf("bare's error: %v", byApp["bare"])
	}
	if len(store.actions) != 3 {
		t.Errorf("one create per app that has the template: %v", store.actions)
	}
	// Replaying the call replays every run it made.
	st, out, body = postJSON(t, s, "/v1/onboarding/resync", hdr("admin", "fleet-1"), `{"version":"0.16.0"}`)
	if st != 200 || out["created"] != float64(0) {
		t.Fatalf("fleet replay: %d %s", st, body)
	}
	// A subset.
	st, out, body = postJSON(t, s, "/v1/onboarding/resync", hdr("admin", "fleet-2"), `{"version":"0.17.0","apps":["shop","shop","mesh"]}`)
	if st != 201 || out["apps"] != float64(2) || out["created"] != float64(2) {
		t.Fatalf("subset: %d %s", st, body)
	}
}

// A body padded past the 64 KiB limit is refused, never read as an empty body (which, for the fleet form, means every app).
func TestResyncOversizedBodyIsNotAnEmptyOne(t *testing.T) {
	s, store, _ := withResync(t)
	padded := strings.Repeat(" ", 64<<10) + `{"apps":["shop"]}`
	for _, path := range []string{"/v1/onboarding/resync", "/v1/apps/shop/onboarding/resync"} {
		if st, _, body := postJSON(t, s, path, hdr("admin", "big"), padded); st != 400 || !strings.Contains(body, "64 KiB") {
			t.Fatalf("%s padded body: %d %s", path, st, body)
		}
	}
	if st, _, body := postJSON(t, s, "/v1/onboarding/resync", hdr("admin", "bad"), `{"apps":`); st != 400 {
		t.Fatalf("malformed body: %d %s", st, body)
	}
	if st, _, body := postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "ws"), "  \n "); st != 201 {
		t.Fatalf("a whitespace body is no body: %d %s", st, body)
	}
	if len(store.actions) != 1 {
		t.Fatalf("only the whitespace-body call may create a run: %v", store.actions)
	}
}

func TestResyncUnconfigured(t *testing.T) {
	s, _, _ := withResync(t)
	s.Onboarding = nil
	if st, out, _ := postJSON(t, s, "/v1/apps/shop/onboarding/resync", hdr("admin", "k1"), ``); st != 503 || out["rule"] != "GP-API-503" {
		t.Fatalf("unconfigured: %d %v", st, out)
	}
}
