package gateverdict

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/glidepath/api/internal/changekind"
)

type fakeClassifications struct {
	c   *changekind.Classification
	err error
}

func (f fakeClassifications) Stored(context.Context, string, int, string) (*changekind.Classification, error) {
	return f.c, f.err
}

type fakeMatrix struct {
	doc string
	err error
}

func (f fakeMatrix) Guardrails(context.Context) ([]byte, error) { return []byte(f.doc), f.err }

// A sast-like content gate: runs for an image release, advisory for a rollback, n/a for a config change and a no-op; and a
// values-like gate that runs for a config change unless no environment of it changed a values file.
const matrixDoc = `{"v":1,"gates":[
 {"name":"sast","effective":{"image-release":"run","rollback":"advisory","config":"n/a","no-op":"n/a"},"narrow":{}},
 {"name":"values","effective":{"image-release":"run","rollback":"run","config":"run","no-op":"n/a"},"narrow":{"config":["no-values-file"]}}]}`

func configPR(fileClasses ...string) *changekind.Classification {
	return &changekind.Classification{Kind: "config", RenderCheck: "none", Head: sha,
		Envs: []changekind.Env{{Cluster: "c", Env: "e", Kind: "config", FileClasses: fileClasses}}}
}

// naWorld is a sast run whose classify step (on the fetch task) says n/a for a config change, from glidepath-api.
func naWorld(kind, applicability, source string) *fakeStore {
	f := world()
	f.taskRuns[0]["status"].(map[string]any)["results"] = []any{
		map[string]any{"name": "change-kind", "value": kind},
		map[string]any{"name": "applicability", "value": applicability},
		map[string]any{"name": "classification-source", "value": source},
	}
	return f
}

func naSvc(f *fakeStore, c fakeClassifications, m fakeMatrix) *Service {
	s := svc(f)
	s.Classifications, s.Matrix = c, m
	return s
}

func TestNotApplicableWhenTheRunAndTheStoreAgree(t *testing.T) {
	f := naWorld("config", "n/a", "api")
	a, err := naSvc(f, fakeClassifications{c: configPR("manifest")}, fakeMatrix{doc: matrixDoc}).Record(context.Background(), runner, ns, run, false)
	if err != nil {
		t.Fatal(err)
	}
	if a.Outcome != Recorded || a.Verdict != "n/a" || a.Ledger[key] != "n/a" || f.records["release-tracking-a"].Data[key] != "n/a" {
		t.Fatalf("n/a is recorded when the run, the stored classification and the matrix agree: %+v", a)
	}
}

func TestNotApplicableNarrowedByAFact(t *testing.T) {
	// The values gate: a config change touching no values file narrows run to n/a; one that touches a values file does not.
	for _, tc := range []struct {
		classes []string
		want    string
	}{{[]string{"manifest"}, "n/a"}, {[]string{"values", "manifest"}, "failure"}} {
		f := naWorld("config", "n/a", "api")
		f.taskRuns[2]["spec"].(map[string]any)["params"].([]any)[0].(map[string]any)["value"] = "values"
		a, err := naSvc(f, fakeClassifications{c: configPR(tc.classes...)}, fakeMatrix{doc: matrixDoc}).Record(context.Background(), runner, ns, run, false)
		if err != nil || a.Verdict != tc.want {
			t.Fatalf("%v: %+v %v", tc.classes, a, err)
		}
	}
}

func TestClassificationMismatchIsAFailure(t *testing.T) {
	good := fakeClassifications{c: configPR("manifest")}
	for name, tc := range map[string]struct {
		f *fakeStore
		c fakeClassifications
		m fakeMatrix
	}{
		"the store says the change is an image release": {naWorld("config", "n/a", "api"), fakeClassifications{c: &changekind.Classification{Kind: "image-release", Head: sha}}, fakeMatrix{doc: matrixDoc}},
		"the run names another kind":                    {naWorld("no-op", "n/a", "api"), good, fakeMatrix{doc: matrixDoc}},
		"the matrix says the gate applies":              {naWorld("config", "n/a", "api"), good, fakeMatrix{doc: strings.Replace(matrixDoc, `"config":"n/a","no-op"`, `"config":"run","no-op"`, 1)}},
		"a render check judges it an image release":     {naWorld("config", "n/a", "api"), fakeClassifications{c: &changekind.Classification{Kind: "config", RenderCheck: "required", Head: sha}}, fakeMatrix{doc: matrixDoc}},
		"the run fell back (fail closed, never n/a)":    {naWorld("config", "n/a", "fallback"), good, fakeMatrix{doc: matrixDoc}},
		"no stored classification":                      {naWorld("config", "n/a", "api"), fakeClassifications{}, fakeMatrix{doc: matrixDoc}},
		"the store cannot be read":                      {naWorld("config", "n/a", "api"), fakeClassifications{err: errors.New("boom")}, fakeMatrix{doc: matrixDoc}},
		"the matrix cannot be read":                     {naWorld("config", "n/a", "api"), good, fakeMatrix{err: errors.New("boom")}},
		"the matrix is empty":                           {naWorld("config", "n/a", "api"), good, fakeMatrix{doc: `{}`}},
		"the gate is not in the matrix (it runs)":       {naWorld("config", "n/a", "api"), good, fakeMatrix{doc: `{"gates":[{"name":"other","effective":{}}]}`}},
	} {
		a, err := naSvc(tc.f, tc.c, tc.m).Record(context.Background(), runner, ns, run, false)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if a.Verdict != "failure" || !strings.HasPrefix(a.Reason, "classification mismatch") || tc.f.records["release-tracking-a"].Data[key] != "failure" {
			t.Errorf("%s: want a failure with the reason classification mismatch, recorded in the ledger: %+v", name, a)
		}
	}
}

func TestNotApplicableWithoutAStoreOrMatrixIsAMismatch(t *testing.T) {
	a, err := svc(naWorld("config", "n/a", "api")).Record(context.Background(), runner, ns, run, false)
	if err != nil || a.Verdict != "failure" || !strings.Contains(a.Reason, MismatchReason) {
		t.Fatalf("%+v %v", a, err)
	}
}

func TestRunClaimsAreOnlyCheckedWhenTheyClaimNA(t *testing.T) {
	// A gate that ran (applicability run or advisory) and passed is success whatever the store says; a run that fails stays failure.
	for _, ap := range []string{"run", "advisory"} {
		a, err := naSvc(naWorld("image-release", ap, "api"), fakeClassifications{}, fakeMatrix{}).Record(context.Background(), runner, ns, run, false)
		if err != nil || a.Verdict != "success" {
			t.Fatalf("%s: %+v %v", ap, a, err)
		}
	}
	f := naWorld("config", "n/a", "api")
	f.taskRuns[1]["status"].(map[string]any)["conditions"] = []any{map[string]any{"type": "Succeeded", "status": "False"}}
	a, _ := naSvc(f, fakeClassifications{c: configPR("manifest")}, fakeMatrix{doc: matrixDoc}).Record(context.Background(), runner, ns, run, false)
	if a.Verdict != "failure" || strings.Contains(a.Reason, "mismatch") {
		t.Fatalf("a failed task is a failure, not n/a: %+v", a)
	}
}

// CG-6: itsm narrows a config change on `unprotected-environment`, a fact only the gate's run can read (cicd.yaml through
// files/lib/protection.sh). glidepath-api accepts the run's n/a for it when everything it can check agrees.
const itsmMatrixDoc = `{"v":1,"gates":[
 {"name":"itsm","effective":{"image-release":"run","rollback":"run","config":"run","no-op":"n/a"},"narrow":{"config":["unprotected-environment"]}}]}`

func itsmWorld(applicability, source string) *fakeStore {
	f := naWorld("config", applicability, source)
	f.taskRuns[2]["spec"].(map[string]any)["params"].([]any)[0].(map[string]any)["value"] = "itsm"
	return f
}

func TestRunAttestedNarrowingIsAcceptedWhenTheRestAgrees(t *testing.T) {
	a, err := naSvc(itsmWorld("n/a", "api"), fakeClassifications{c: configPR("values")}, fakeMatrix{doc: itsmMatrixDoc}).Record(context.Background(), runner, ns, run, false)
	if err != nil || a.Verdict != "n/a" {
		t.Fatalf("itsm n/a for an unprotected config change is recorded n/a: %+v %v", a, err)
	}
}

func TestRunAttestedNarrowingIsRefusedOtherwise(t *testing.T) {
	cfg := fakeClassifications{c: configPR("values")}
	for name, tc := range map[string]struct {
		f *fakeStore
		c fakeClassifications
		m fakeMatrix
	}{
		"the store says image release":                {itsmWorld("n/a", "api"), fakeClassifications{c: &changekind.Classification{Kind: "image-release", Head: sha}}, fakeMatrix{doc: itsmMatrixDoc}},
		"the store says rollback":                     {itsmWorld("n/a", "api"), fakeClassifications{c: &changekind.Classification{Kind: "rollback", Head: sha}}, fakeMatrix{doc: itsmMatrixDoc}},
		"a render check judges it an image release":   {itsmWorld("n/a", "api"), fakeClassifications{c: &changekind.Classification{Kind: "config", RenderCheck: "required", Head: sha}}, fakeMatrix{doc: itsmMatrixDoc}},
		"the run fell back":                           {itsmWorld("n/a", "fallback"), cfg, fakeMatrix{doc: itsmMatrixDoc}},
		"the matrix names no narrowing for the gate":  {itsmWorld("n/a", "api"), cfg, fakeMatrix{doc: strings.Replace(itsmMatrixDoc, `"narrow":{"config":["unprotected-environment"]}`, `"narrow":{}`, 1)}},
		"the matrix narrows it on another reason":     {itsmWorld("n/a", "api"), cfg, fakeMatrix{doc: strings.Replace(itsmMatrixDoc, "unprotected-environment", "no-values-file", 1)}},
		"the gate's config row is advisory, not run":  {itsmWorld("n/a", "api"), cfg, fakeMatrix{doc: strings.Replace(itsmMatrixDoc, `"config":"run"`, `"config":"advisory"`, 1)}},
		"the gate's config row is n/a (a bare claim)": {itsmWorld("run", "api"), cfg, fakeMatrix{doc: itsmMatrixDoc}},
		"no stored classification":                    {itsmWorld("n/a", "api"), fakeClassifications{}, fakeMatrix{doc: itsmMatrixDoc}},
	} {
		a, err := naSvc(tc.f, tc.c, tc.m).Record(context.Background(), runner, ns, run, false)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if name == "the gate's config row is n/a (a bare claim)" {
			// A run that claims run is no claim of n/a at all: success, as for any gate that ran.
			if a.Verdict != "success" {
				t.Errorf("%s: %+v", name, a)
			}
			continue
		}
		if a.Verdict != "failure" || !strings.HasPrefix(a.Reason, "classification mismatch") {
			t.Errorf("%s: want a classification mismatch: %+v", name, a)
		}
	}
	// The run claims another kind than the store holds.
	f := itsmWorld("n/a", "api")
	f.taskRuns[0]["status"].(map[string]any)["results"].([]any)[0].(map[string]any)["value"] = "no-op"
	a, _ := naSvc(f, cfg, fakeMatrix{doc: itsmMatrixDoc}).Record(context.Background(), runner, ns, run, false)
	if a.Verdict != "failure" || !strings.HasPrefix(a.Reason, "classification mismatch") {
		t.Errorf("a run naming another kind: %+v", a)
	}
}
