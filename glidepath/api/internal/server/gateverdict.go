package server

// POST /v1/apps/{app}/pipelineruns/{name}/gate-verdict (internal/gateverdict, docs/admin/api.md#gate-verdicts): records the
// verdict of the gate run {name} for its commit in the release record's gate ledger, and answers with this commit's ledger.
// Called by the promotion-ready step of comment-pr-check-result (a finally task) with a projected token for audience
// glidepath-gate-verdict; the body is not read. Tier T1: it writes, as glidepath-api's own account.

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"

	"github.com/glidepath/api/internal/apps"
	"github.com/glidepath/api/internal/auth"
	"github.com/glidepath/api/internal/gateverdict"
)

func (s *Server) recordGateVerdict(ctx context.Context, w http.ResponseWriter, r *http.Request, c *auth.Caller, app *apps.App) error {
	if s.GateVerdict == nil {
		return &auth.Error{Status: http.StatusServiceUnavailable, Rule: "GP-API-503", Msg: "gate verdicts are not configured on this glidepath-api"}
	}
	dry, err := dryRun(r)
	if err != nil {
		return err
	}
	// The body is a trigger only: drained (bounded) and never read for anything.
	io.Copy(io.Discard, io.LimitReader(r.Body, 4096))
	a, err := s.GateVerdict.Record(ctx, c, app.Namespace, r.PathValue("name"), dry)
	if err != nil {
		return err
	}
	note(w, "outcome", a.Outcome, "gate", a.Gate, "key", a.Key, "verdict", a.Verdict, "record", a.Record, "pod", c.PodName)
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, a)
	return nil
}

// POST /v1/apps/{app}/pipelineruns/{name}/children (orchestrated gates, GO-1): the run-gates task of the gates- run {name} registers a
// child PipelineRun it created ({name, uid, gate}) before the child can report its verdict. Projected token for audience
// glidepath-gate-orchestrator. Tier T1: it writes the registration store, as glidepath-api's own account.
func (s *Server) registerGateChild(ctx context.Context, w http.ResponseWriter, r *http.Request, c *auth.Caller, app *apps.App) error {
	if s.GateVerdict == nil || s.GateVerdict.Children == nil {
		return &auth.Error{Status: http.StatusServiceUnavailable, Rule: "GP-API-503", Msg: "gate child registrations are not configured on this glidepath-api"}
	}
	dry, err := dryRun(r)
	if err != nil {
		return err
	}
	var req gateverdict.ChildRequest
	if err := readGVBody(r, &req); err != nil {
		return err
	}
	reg, err := s.GateVerdict.Register(ctx, c, app.Namespace, r.PathValue("name"), req, dry)
	if err != nil {
		return err
	}
	note(w, "outcome", reg.Outcome, "child", reg.Child, "uid", reg.UID, "gate", reg.Gate, "pod", c.PodName)
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, reg)
	return nil
}

// POST /v1/apps/{app}/pipelineruns/{name}/gate-plan (orchestrated gates, GO-1): the plan task of the gates- run {name} records n/a for
// each gate it found not applicable; each claim is checked against the stored classification and the matrix (else failure).
// Projected token for audience glidepath-gate-orchestrator. Tier T1: it writes the gate ledger, as glidepath-api's own account.
func (s *Server) recordGatePlan(ctx context.Context, w http.ResponseWriter, r *http.Request, c *auth.Caller, app *apps.App) error {
	if s.GateVerdict == nil {
		return &auth.Error{Status: http.StatusServiceUnavailable, Rule: "GP-API-503", Msg: "gate verdicts are not configured on this glidepath-api"}
	}
	dry, err := dryRun(r)
	if err != nil {
		return err
	}
	var req gateverdict.PlanRequest
	if err := readGVBody(r, &req); err != nil {
		return err
	}
	pa, err := s.GateVerdict.GatePlan(ctx, c, app.Namespace, r.PathValue("name"), req, dry)
	if err != nil {
		return err
	}
	var recorded []string
	for _, v := range pa.Verdicts {
		recorded = append(recorded, v.Gate+"="+v.Outcome+":"+v.Verdict)
	}
	note(w, "sha", pa.Sha, "gates", strings.Join(recorded, ","), "pod", c.PodName)
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, pa)
	return nil
}

// readGVBody decodes a gate-orchestrator route's JSON body: one object, at most 16 KiB, no unknown fields.
func readGVBody(r *http.Request, v any) error {
	raw, err := io.ReadAll(io.LimitReader(r.Body, 16<<10+1))
	if err != nil {
		return gateverdict.Invalid{What: "the body could not be read: " + err.Error()}
	}
	if len(raw) > 16<<10 {
		return gateverdict.Invalid{What: "the body is larger than 16 KiB"}
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if err := d.Decode(v); err != nil {
		return gateverdict.Invalid{What: "the body is not the JSON object this call takes: " + err.Error()}
	}
	return nil
}
