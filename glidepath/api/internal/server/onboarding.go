package server

// Resync of the onboarding files (docs/admin/api.md#resync-the-onboarding-files, internal/onboarding): tier T2, verb `resync` on
// `onboarding.glidepath.hangar.io`, held by the chart's glidepath-api-onboarding-admin ClusterRole (api.onboardingAdmins). The
// one-app form is authorized in the app's namespace; the fleet form cluster-wide. Both only start a PipelineRun from the app's own
// resync-onboarding TriggerTemplate, whose Pipeline opens a pull request a person merges.

import (
	"context"
	"net/http"
	"strconv"
	"strings"

	"github.com/glidepath/api/internal/apps"
	"github.com/glidepath/api/internal/auth"
	"github.com/glidepath/api/internal/environments"
	"github.com/glidepath/api/internal/onboarding"
	"github.com/glidepath/api/internal/pipelineruns"
)

type resyncRequest struct {
	// Version is the stamp: any plain label. Empty: the API's configured catalog version.
	Version string `json:"version,omitempty"`
	// Apps limits a fleet resync to these apps; empty is every app and InfraService.
	Apps []string `json:"apps,omitempty"`
}

// readOptionalBody is readBody that accepts no body at all.
// Only a body that is empty (or only white space) is "no body": one over the limit or malformed is refused, so a padded request
// never reads as an empty one (which, for the fleet form, means every app).
func readOptionalBody(r *http.Request, v any) error {
	if err := readBody(r, v); err != nil {
		if e, ok := err.(environments.Invalid); ok && e.What == "a JSON body is required" {
			return nil
		}
		return err
	}
	return nil
}

func (s *Server) resyncOnboarding(ctx context.Context, w http.ResponseWriter, r *http.Request, c *auth.Caller, app *apps.App) error {
	if s.Onboarding == nil {
		return unconfigured("onboarding resync")
	}
	var body resyncRequest
	if err := readOptionalBody(r, &body); err != nil {
		return err
	}
	if len(body.Apps) > 0 {
		return environments.Invalid{What: `"apps" is for the fleet form (POST /v1/onboarding/resync)`}
	}
	dry, err := dryRun(r)
	if err != nil {
		return err
	}
	key := r.Header.Get("Idempotency-Key")
	if err = pipelineruns.ValidKey(key); err != nil {
		return err
	}
	version, err := s.Onboarding.ResolveVersion(body.Version)
	if err != nil {
		return err
	}
	out, err := s.Onboarding.Resync(ctx, app, version, initiator(c), key, dry)
	if err != nil {
		return err
	}
	note(w, "version", version, "created", out.PipelineRun, "replayed", out.Replayed)
	status := http.StatusOK
	if !out.Replayed && !dry {
		status = http.StatusCreated
	}
	writeTowerJSON(w, status, out)
	return nil
}

// resyncFleet starts the one-app resync for every app (or the named ones). One app failing does not stop the rest: each answer
// carries its own error, and the call is 200 (201 when any run was created) unless the request itself was refused.
func (s *Server) resyncFleet(ctx context.Context, w http.ResponseWriter, r *http.Request, c *auth.Caller, _ *apps.App) error {
	if s.Onboarding == nil {
		return unconfigured("onboarding resync")
	}
	var body resyncRequest
	if err := readOptionalBody(r, &body); err != nil {
		return err
	}
	dry, err := dryRun(r)
	if err != nil {
		return err
	}
	key := r.Header.Get("Idempotency-Key")
	if err = pipelineruns.ValidKey(key); err != nil {
		return err
	}
	version, err := s.Onboarding.ResolveVersion(body.Version)
	if err != nil {
		return err
	}
	all, err := s.Apps.List(ctx)
	if err != nil {
		return err
	}
	targets := all
	if len(body.Apps) > 0 {
		byName := map[string]*apps.App{}
		for _, a := range all {
			byName[a.Name] = a
		}
		targets = nil
		seen := map[string]bool{}
		for _, n := range body.Apps {
			if seen[n] {
				continue
			}
			seen[n] = true
			a, ok := byName[n]
			if !ok {
				return apps.NotFound{Name: n}
			}
			targets = append(targets, a)
		}
	}
	if len(targets) > onboarding.MaxFleet {
		return environments.Invalid{What: "too many apps for one call: name at most " + strconv.Itoa(onboarding.MaxFleet) + " in \"apps\""}
	}
	results := make([]*onboarding.Result, 0, len(targets))
	created, failed := 0, 0
	var failures []string
	for _, a := range targets {
		res, err := s.Onboarding.Resync(ctx, a, version, initiator(c), key, dry)
		if err != nil {
			status, ae := classify(err)
			res = &onboarding.Result{App: a.Name, Version: version, Error: ae.Error}
			if ae.Hint != "" {
				res.Error += " (" + ae.Hint + ")"
			}
			if status >= 500 {
				res.Error = "could not start: " + res.Error
			}
			failed++
			failures = append(failures, a.Name)
		} else if !res.Replayed && !dry {
			created++
		}
		results = append(results, res)
	}
	note(w, "version", version, "apps", len(targets), "created", created, "failed", strings.Join(failures, ","))
	status := http.StatusOK
	if created > 0 {
		status = http.StatusCreated
	}
	writeTowerJSON(w, status, map[string]any{"version": version, "apps": len(targets), "created": created, "failed": failed, "results": results})
	return nil
}

func unconfigured(what string) error {
	return &auth.Error{Status: http.StatusServiceUnavailable, Rule: "GP-API-503", Msg: what + " is not configured on this glidepath-api"}
}
