package gateverdict

// The verdict n/a (change-aware release gates, CG-4; hangar specs/plans/change-aware-release-gates.md section 6.2): a gate that
// does not apply to the PR head's change kind is recorded as n/a in the ledger instead of success, so no reader mistakes
// "nothing to judge" for "judged and passed".
//
// The route never takes the run's word for it. The gate's classify step left its answer on a TaskRun of the run (results
// change-kind, applicability, classification-source); this file checks that claim against what glidepath-api itself stored for the
// head (internal/changekind, write-once) and against the release-guardrails matrix the Pipelines were rendered from
// (glidepath-catalog.guardrailMatrix), recomputing the gate's applicability with the same rules as the catalog's jq
// (glidepath-catalog.applicabilityJq: judged_kind, gate_plan). If they agree the verdict is n/a; if not, it is a failure with
// the reason "classification mismatch". Anything that cannot be checked (no stored classification, no matrix, a fallback
// answer) is a mismatch too: fail closed, never n/a on a doubt.

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/glidepath/api/internal/changekind"
)

// NA is the verdict of a gate that does not apply to the change.
const NA = "n/a"

// MismatchReason is the reason recorded with a failure when a run's n/a claim does not match the stored classification and matrix.
const MismatchReason = "classification mismatch"

// GuardrailsNamespace and GuardrailsConfigMap hold the rendered class x kind matrix (charts/glidepath-catalog/templates/release-guardrails.yaml).
// Every ServiceAccount may read it.
const (
	GuardrailsNamespace = "platform-catalog"
	GuardrailsConfigMap = "release-guardrails"
	GuardrailsKey       = "matrix.json"
)

// Classifications is the API's own stored classification of a pull request head (changekind.Service.Stored): nil, nil when none.
type Classifications interface {
	Stored(ctx context.Context, ns string, pr int, head string) (*changekind.Classification, error)
}

// Guardrails reads the release-guardrails matrix document (matrix.json).
type Guardrails interface {
	Guardrails(ctx context.Context) ([]byte, error)
}

// matrix is the part of the release-guardrails document the check reads.
type matrix struct {
	Gates []struct {
		Name      string              `json:"name"`
		Effective map[string]string   `json:"effective"`
		Narrow    map[string][]string `json:"narrow"`
	} `json:"gates"`
}

// claim is what a run's classify step said about its gate.
type claim struct {
	kind, applicability, source string
}

// claims reads the classify step's results from the run's own TaskRuns, as comment-pr does: a TaskRun whose classification-source is
// api or fallback asked (a decide-phase run of the same Task answers none and is not a claim).
func claims(run map[string]any, trs []map[string]any) []claim {
	var out []claim
	for _, tr := range trs {
		name := str(run, "metadata", "name")
		if mapOf(tr, "metadata", "labels")[labelPipelineRun] != name || !ownedBy(tr, name, str(run, "metadata", "uid")) {
			continue
		}
		res := map[string]string{}
		for _, r := range list(tr, "status", "results") {
			if m, ok := r.(map[string]any); ok {
				n, _ := m["name"].(string)
				v, _ := m["value"].(string)
				res[n] = v
			}
		}
		if s := res["classification-source"]; s == "api" || s == "fallback" {
			out = append(out, claim{kind: res["change-kind"], applicability: res["applicability"], source: s})
		}
	}
	return out
}

// judgedKind is glidepath-catalog.applicabilityJq judged_kind: the kind the gates judge.
func judgedKind(c *changekind.Classification) string {
	switch {
	case !slices.Contains([]string{"image-release", "rollback", "config", "no-op"}, c.Kind):
		return "image-release"
	case c.RenderCheck == "required":
		return "image-release"
	}
	return c.Kind
}

// runAttested lists the narrowing reasons whose fact only the gate's own run can observe, so glidepath-api cannot recompute them
// from the stored classification (CG-6: "unprotected-environment", read by the classify step through files/lib/protection.sh from
// cicd.yaml, which glidepath-api does not hold). A run's n/a claim for such a reason is accepted only when everything glidepath-api
// CAN check agrees: a stored config classification judged config, the gate's effective row is run for config, and the matrix
// names the reason for that gate. The run is the platform's own gate Task (taskRef through the cluster resolver), not the app's code.
var runAttested = []string{"unprotected-environment"}

// attestable reports whether a run's n/a claim for gate can rest on a run-attested narrowing reason for the stored classification c.
func (m *matrix) attestable(gate string, c *changekind.Classification) bool {
	if judgedKind(c) != "config" || c.Kind != "config" {
		return false
	}
	for _, g := range m.Gates {
		if g.Name != gate || g.Effective["config"] != "run" {
			continue
		}
		for _, r := range g.Narrow["config"] {
			if slices.Contains(runAttested, r) {
				return true
			}
		}
	}
	return false
}

// factsHold is glidepath-catalog.applicabilityJq facts_hold: whether narrowing reason r holds for c; false when c lacks the fact.
func factsHold(r string, c *changekind.Classification) bool {
	if r != "no-values-file" || len(c.Envs) == 0 {
		return false
	}
	for _, e := range c.Envs {
		if e.FileClasses == nil || slices.Contains(e.FileClasses, "values") {
			return false
		}
	}
	return true
}

// applicability is glidepath-catalog.applicabilityJq gate_plan for gate in m and classification c: run, advisory or n/a. A gate the
// matrix does not list runs (the same default as the classify step).
func (m *matrix) applicability(gate string, c *changekind.Classification) string {
	k := judgedKind(c)
	a := "run"
	var narrow map[string][]string
	for _, g := range m.Gates {
		if g.Name == gate {
			if v, ok := g.Effective[k]; ok {
				a = v
			}
			narrow = g.Narrow
		}
	}
	if a == "run" && k == c.Kind {
		for _, r := range narrow[k] {
			if factsHold(r, c) {
				return NA
			}
		}
	}
	return a
}

// check turns a success into n/a when the run claims it and the stored classification and the matrix agree, and into a failure with
// MismatchReason when they do not. A run that claims nothing is n/a-free: the verdict stays as derived.
func (s *Service) check(ctx context.Context, ns string, a *Answer, run map[string]any, trs []map[string]any) (string, string) {
	return s.checkClaims(ctx, ns, a, claims(run, trs))
}

// checkClaims is check for claims cs, wherever they were read from (a run's TaskRuns, or a gates- run's plan: GatePlan).
func (s *Service) checkClaims(ctx context.Context, ns string, a *Answer, cs []claim) (string, string) {
	if !slices.ContainsFunc(cs, func(c claim) bool { return c.applicability == NA }) {
		return a.Verdict, a.Reason
	}
	mismatch := func(format string, args ...any) (string, string) {
		return "failure", MismatchReason + ": " + fmt.Sprintf(format, args...)
	}
	if s.Classifications == nil || s.Matrix == nil {
		return mismatch("glidepath-api cannot check the claim: classifications or the release-guardrails matrix are not configured")
	}
	stored, err := s.Classifications.Stored(ctx, ns, a.PullRequest, a.Sha)
	if err != nil {
		return mismatch("the stored classification of %s could not be read: %v", a.Sha[:12], err)
	}
	if stored == nil {
		return mismatch("glidepath-api has no stored classification of %s", a.Sha[:12])
	}
	raw, err := s.Matrix.Guardrails(ctx)
	if err != nil {
		return mismatch("the release-guardrails matrix could not be read: %v", err)
	}
	var m matrix
	if err := json.Unmarshal(raw, &m); err != nil || len(m.Gates) == 0 {
		return mismatch("the release-guardrails matrix does not parse or lists no gates")
	}
	want := m.applicability(a.Gate, stored)
	for _, c := range cs {
		attested := want == "run" && c.applicability == NA && c.source == "api" && c.kind == stored.Kind && m.attestable(a.Gate, stored)
		switch {
		case attested:
			continue
		case c.source != "api":
			return mismatch("the run's classification came from %q, not glidepath-api", c.source)
		case c.kind != stored.Kind:
			return mismatch("the run says %s, glidepath-api stored %s", c.kind, stored.Kind)
		case c.applicability != want:
			return mismatch("the run says %s for %s, the stored classification and matrix say %s", c.applicability, a.Gate, want)
		}
	}
	return NA, fmt.Sprintf("not applicable to a %s change (the run, glidepath-api's stored classification and the release-guardrails matrix agree)", strings.TrimSpace(stored.Kind))
}
