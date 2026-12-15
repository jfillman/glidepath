package gateverdict

import (
	"context"
	"errors"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/glidepath/api/internal/auth"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
)

const (
	parent    = "gates-x7k2p"
	parentUID = "11111111-1111-4111-8111-111111111111"
	child     = "gates-x7k2p-sast"
	childUID  = "22222222-2222-4222-8222-222222222222"
	otherUID  = "33333333-3333-4333-8333-333333333333"
)

// fakeChildren is the registration store, with the API server's resourceVersion check on a patch.
type fakeChildren struct {
	mu     sync.Mutex
	stores map[string]*corev1.ConfigMap
}

func (f *fakeChildren) ChildStore(_ context.Context, _ string, name string) (*corev1.ConfigMap, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if cm, ok := f.stores[name]; ok {
		return cm.DeepCopy(), nil
	}
	return nil, nil
}

func (f *fakeChildren) ChildStores(_ context.Context, _ string) ([]corev1.ConfigMap, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []corev1.ConfigMap
	for _, cm := range f.stores {
		out = append(out, *cm.DeepCopy())
	}
	return out, nil
}

func (f *fakeChildren) CreateChildStore(_ context.Context, _ string, cm *corev1.ConfigMap) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if _, ok := f.stores[cm.Name]; ok {
		return ErrConflict
	}
	c := cm.DeepCopy()
	c.ResourceVersion = "1"
	f.stores[cm.Name] = c
	return nil
}

func (f *fakeChildren) PatchChildStore(_ context.Context, _ string, name, rv string, data map[string]string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	cm := f.stores[name]
	if cm.ResourceVersion != rv {
		return ErrConflict
	}
	for k, v := range data {
		cm.Data[k] = v
	}
	cm.ResourceVersion += "1"
	return nil
}

func ownerRef(name, uid string, controller bool) map[string]any {
	return map[string]any{"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "name": name, "uid": uid, "controller": controller}
}

// childTaskRun is a TaskRun of run (uid) for pipeline task task.
func childTaskRun(run, uid, task, status string) map[string]any {
	conds := []any{}
	if status != "" {
		conds = append(conds, map[string]any{"type": "Succeeded", "status": status})
	}
	return map[string]any{
		"metadata": map[string]any{"name": run + "-" + task, "labels": map[string]any{labelPipelineRun: run, labelPipelineTask: task},
			"ownerReferences": []any{ownerRef(run, uid, true)}},
		"status": map[string]any{"conditions": conds, "podName": run + "-" + task + "-pod"},
	}
}

func taskPod(run, pipelineTask, task, memberOf, uid string) *corev1.Pod {
	return &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: run + "-" + pipelineTask + "-pod", UID: types.UID(uid),
		Labels: map[string]string{labelPipelineRun: run, labelPipelineTask: pipelineTask, labelTask: task,
			labelMemberOf: memberOf, labelTaskRun: run + "-" + pipelineTask}}}
}

// orchWorld is world() plus a gates- run PaC started for PR 12 (its plan and run-gates TaskRuns and pods) and one child of it, the
// sast gate, created by run-gates with a controlling ownerReference, whose scan succeeded, with its comment-pr TaskRun and pod. The
// child carries no PaC labels and no gate-name a verdict could be read from. Nothing is registered yet.
func orchWorld() (*fakeStore, *fakeChildren) {
	f := world()
	f.runs[parent] = map[string]any{
		"metadata": map[string]any{
			"name": parent, "uid": parentUID, "creationTimestamp": "2026-11-20T11:49:00Z",
			"labels":      map[string]any{pacPullRequest: "12", pacSha: sha, pacOriginalPRName: "gates"},
			"annotations": map[string]any{pacSha: sha, pacRepoURL: "https://github.com/jfillman/gitops-shop"},
		},
		"status": map[string]any{"startTime": "2026-11-20T11:49:00Z"},
	}
	f.runs[child] = map[string]any{
		"metadata": map[string]any{
			"name": child, "uid": childUID, "creationTimestamp": "2026-11-20T11:50:00Z",
			"ownerReferences": []any{ownerRef(parent, parentUID, true)},
		},
		"spec": map[string]any{"timeouts": map[string]any{"tasks": "14m0s"}},
		"status": map[string]any{
			"startTime":    "2026-11-20T11:50:00Z",
			"pipelineSpec": map[string]any{"tasks": []any{map[string]any{"name": "scan"}}},
		},
	}
	comment := childTaskRun(child, childUID, "comment-pr", "")
	// A gate-name on the child is never read: the gate comes from the registration.
	comment["spec"] = map[string]any{"params": []any{map[string]any{"name": "gate-name", "value": "values"}}}
	f.taskRuns = append(f.taskRuns,
		childTaskRun(parent, parentUID, "plan", "True"), childTaskRun(parent, parentUID, "run-gates", ""),
		childTaskRun(child, childUID, "scan", "True"), comment)
	for _, p := range []*corev1.Pod{
		taskPod(parent, "plan", PlanTask, "tasks", "plan-pod-uid"),
		taskPod(parent, "run-gates", RegisterTask, "tasks", "run-gates-pod-uid"),
		taskPod(child, "comment-pr", CallerTask, "finally", "child-comment-pod-uid"),
	} {
		f.pods[p.Name] = p
	}
	return f, &fakeChildren{stores: map[string]*corev1.ConfigMap{}}
}

var (
	runGates     = &auth.Caller{User: "system:serviceaccount:" + ns + ":gate-orchestrator", PodName: parent + "-run-gates-pod", PodUID: "run-gates-pod-uid"}
	planner      = &auth.Caller{User: "system:serviceaccount:" + ns + ":gate-orchestrator", PodName: parent + "-plan-pod", PodUID: "plan-pod-uid"}
	childComment = &auth.Caller{User: "system:serviceaccount:" + ns + ":pipeline-runner", PodName: child + "-comment-pr-pod", PodUID: "child-comment-pod-uid"}
	sastChild    = ChildRequest{Name: child, UID: childUID, Gate: "sast"}
)

func orchSvc(f *fakeStore, c *fakeChildren) *Service {
	s := svc(f)
	s.Children, s.OrchestratorAccounts, s.Matrix = c, []string{"gate-orchestrator"}, fakeMatrix{doc: matrixDoc}
	return s
}

func wantRefused(t *testing.T, err error, contains string) {
	t.Helper()
	var r Refused
	if !errors.As(err, &r) || !strings.Contains(err.Error(), contains) {
		t.Fatalf("want Refused containing %q, got %T %v", contains, err, err)
	}
}

func TestARegisteredChildOfAPaCStartedGatesRunRecordsAVerdict(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	reg, err := s.Register(context.Background(), runGates, ns, parent, sastChild, false)
	if err != nil {
		t.Fatal(err)
	}
	if reg.Outcome != Registered || reg.Store != "gate-children-"+parent {
		t.Fatalf("%+v", reg)
	}
	cm := c.stores["gate-children-"+parent]
	if cm.Data[child] != childUID+" sast" || len(cm.OwnerReferences) != 1 || string(cm.OwnerReferences[0].UID) != parentUID ||
		cm.Labels[labelSubcomponent] != ChildStoreSubcomponent {
		t.Fatalf("the store: one key per child, the gates- run its only owner: %+v", cm)
	}
	if reg, err := s.Register(context.Background(), runGates, ns, parent, sastChild, false); err != nil || reg.Outcome != AlreadyRegistered {
		t.Fatalf("a retried registration: %+v %v", reg, err)
	}
	a, err := s.Record(context.Background(), childComment, ns, child, false)
	if err != nil {
		t.Fatal(err)
	}
	// The gate is the registration's (sast), not the child's gate-name param (values); PR and commit are the parent's.
	if a.Outcome != Recorded || a.Gate != "sast" || a.Verdict != "success" || a.PullRequest != 12 || a.Sha != sha || a.PrURL != prURL {
		t.Fatalf("%+v", a)
	}
	d := f.records["release-tracking-a"].Data
	if d[key] != "success" || d[rkey] != "2026-11-20T11:50:00Z "+child+" "+childUID {
		t.Fatalf("the ledger, stamped with the child run: %v", d)
	}
	// The existing rules stay: once per run.
	if a, err := s.Record(context.Background(), childComment, ns, child, false); err != nil || a.Outcome != AlreadyRecorded {
		t.Fatalf("a retry: %+v %v", a, err)
	}
}

func TestAChildWithACorrectOwnerThatWasNeverRegisteredIsRefused(t *testing.T) {
	f, c := orchWorld()
	_, err := orchSvc(f, c).Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "never registered")
	// Another child of the same parent registered: still not this one.
	f2, c2 := orchWorld()
	s := orchSvc(f2, c2)
	f2.runs["gates-x7k2p-sbom"] = map[string]any{"metadata": map[string]any{"name": "gates-x7k2p-sbom", "uid": otherUID,
		"ownerReferences": []any{ownerRef(parent, parentUID, true)}}}
	if _, err := s.Register(context.Background(), runGates, ns, parent, ChildRequest{Name: "gates-x7k2p-sbom", UID: otherUID, Gate: "values"}, false); err != nil {
		t.Fatal(err)
	}
	_, err = s.Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "never registered")
	if _, ok := f.records["release-tracking-a"].Data[key]; ok {
		t.Fatal("a refused child wrote")
	}
}

func TestARegisteredNameRecreatedWithAnotherUIDIsRefused(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	if _, err := s.Register(context.Background(), runGates, ns, parent, sastChild, false); err != nil {
		t.Fatal(err)
	}
	// The child is deleted and a PipelineRun of the same name made again (same owner reference): another uid.
	md := f.runs[child]["metadata"].(map[string]any)
	md["uid"] = otherUID
	for _, tr := range f.taskRuns {
		if mapOf(tr, "metadata", "labels")[labelPipelineRun] == child {
			tr["metadata"].(map[string]any)["ownerReferences"] = []any{ownerRef(child, otherUID, true)}
		}
	}
	_, err := s.Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "recreated under a registered name")
	// Re-registering the new uid under the same name is a conflict: a registration never changes.
	_, err = s.Register(context.Background(), runGates, ns, parent, ChildRequest{Name: child, UID: otherUID, Gate: "sast"}, false)
	var cf Conflict
	if !errors.As(err, &cf) {
		t.Fatalf("want Conflict, got %v", err)
	}
}

func TestARegistrationFromAnyPodButThatRunsRunGatesPodIsRefused(t *testing.T) {
	f, c := orchWorld()
	// A second gates- run PaC started, with its own run-gates pod.
	f.runs["gates-other"] = map[string]any{"metadata": map[string]any{"name": "gates-other", "uid": otherUID,
		"labels": map[string]any{pacPullRequest: "12"}, "annotations": map[string]any{pacSha: sha, pacRepoURL: "https://github.com/jfillman/gitops-shop"}}}
	f.taskRuns = append(f.taskRuns, childTaskRun("gates-other", otherUID, "run-gates", ""))
	f.pods["gates-other-run-gates-pod"] = taskPod("gates-other", "run-gates", RegisterTask, "tasks", "other-pod-uid")
	orch := "system:serviceaccount:" + ns + ":gate-orchestrator"
	cases := []struct {
		name   string
		caller *auth.Caller
		want   string
	}{
		{"the plan pod of the same run", planner, `"plan" task`},
		{"the child's own comment-pr pod", &auth.Caller{User: orch, PodName: child + "-comment-pr-pod", PodUID: "child-comment-pod-uid"}, "belongs to run"},
		{"another gates- run's run-gates pod", &auth.Caller{User: orch, PodName: "gates-other-run-gates-pod", PodUID: "other-pod-uid"}, "belongs to run"},
		{"the right pod, another account", &auth.Caller{User: "system:serviceaccount:" + ns + ":pipeline-runner", PodName: runGates.PodName, PodUID: runGates.PodUID}, "may not register"},
		{"the right account in another namespace", &auth.Caller{User: "system:serviceaccount:app-other-cicd:gate-orchestrator", PodName: runGates.PodName, PodUID: runGates.PodUID}, "may not register"},
		{"a token without pod claims", &auth.Caller{User: orch}, "not bound to a pod"},
		{"a pod recreated under the name", &auth.Caller{User: orch, PodName: runGates.PodName, PodUID: "stale"}, "not the pod it was minted for"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := orchSvc(f, c).Register(context.Background(), tc.caller, ns, parent, sastChild, false)
			wantRefused(t, err, tc.want)
		})
	}
	if len(c.stores) != 0 {
		t.Fatalf("a refused registration wrote: %v", c.stores)
	}
}

func TestARegistrationThatDoesNotHoldIsNotRecorded(t *testing.T) {
	cases := []struct {
		name string
		edit func(f *fakeStore)
		req  ChildRequest
		want any
	}{
		{"a gate not in the matrix", nil, ChildRequest{Name: child, UID: childUID, Gate: "made-up"}, NotGate{}},
		{"the uid is not the child's", nil, ChildRequest{Name: child, UID: otherUID, Gate: "sast"}, NotGate{}},
		{"the child is not owned by the gates- run", func(f *fakeStore) {
			f.runs[child]["metadata"].(map[string]any)["ownerReferences"] = []any{ownerRef("gates-zzz", parentUID, true)}
		}, sastChild, NotGate{}},
		{"the parent was not started by PaC", func(f *fakeStore) {
			f.runs[parent]["metadata"].(map[string]any)["labels"] = map[string]any{}
		}, sastChild, NotGate{}},
		{"no such child", nil, ChildRequest{Name: "gates-x7k2p-nope", UID: childUID, Gate: "sast"}, NotFound{}},
		{"a malformed uid", nil, ChildRequest{Name: child, UID: "x", Gate: "sast"}, Invalid{}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			f, c := orchWorld()
			if tc.edit != nil {
				tc.edit(f)
			}
			_, err := orchSvc(f, c).Register(context.Background(), runGates, ns, parent, tc.req, false)
			ok := false
			switch tc.want.(type) {
			case NotGate:
				var e NotGate
				ok = errors.As(err, &e)
			case NotFound:
				var e NotFound
				ok = errors.As(err, &e)
			case Invalid:
				var e Invalid
				ok = errors.As(err, &e)
			}
			if !ok || len(c.stores) != 0 {
				t.Fatalf("want %T, got %T %v (stores %v)", tc.want, err, err, c.stores)
			}
		})
	}
	// A run that is not a gates- run cannot register anything, even with the right task labels.
	f, c := orchWorld()
	_, err := orchSvc(f, c).Register(context.Background(), runGates, ns, run, sastChild, false)
	wantRefused(t, err, "belongs to run")
}

func TestAPipelineRunWithCopiedLabelsAndNoSuchOwnerIsRefused(t *testing.T) {
	// A registered child name, its owner removed and the parent's PaC labels and annotations copied onto it.
	f, c := orchWorld()
	s := orchSvc(f, c)
	if _, err := s.Register(context.Background(), runGates, ns, parent, sastChild, false); err != nil {
		t.Fatal(err)
	}
	md := f.runs[child]["metadata"].(map[string]any)
	delete(md, "ownerReferences")
	md["labels"] = f.runs[parent]["metadata"].(map[string]any)["labels"]
	md["annotations"] = f.runs[parent]["metadata"].(map[string]any)["annotations"]
	_, err := s.Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "labels of a gates- run")

	// The same without the gates- label: still registered as a child, so never a fanout run.
	delete(md["labels"].(map[string]any), pacOriginalPRName)
	md["labels"] = map[string]any{pacPullRequest: "12"}
	_, err = s.Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "registered as a child")

	// Never registered, labels copied from the gates- run, no owner.
	f2, c2 := orchWorld()
	md2 := f2.runs[child]["metadata"].(map[string]any)
	delete(md2, "ownerReferences")
	md2["labels"] = f2.runs[parent]["metadata"].(map[string]any)["labels"]
	md2["annotations"] = f2.runs[parent]["metadata"].(map[string]any)["annotations"]
	_, err = orchSvc(f2, c2).Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "labels of a gates- run")

	// An owner reference that is not the controller, or two controllers: not a child of anything.
	f3, c3 := orchWorld()
	s3 := orchSvc(f3, c3)
	if _, err := s3.Register(context.Background(), runGates, ns, parent, sastChild, false); err != nil {
		t.Fatal(err)
	}
	f3.runs[child]["metadata"].(map[string]any)["ownerReferences"] = []any{ownerRef(parent, parentUID, false)}
	_, err = s3.Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "not exactly one controlling ownerReference")
	for _, d := range []*fakeStore{f, f2, f3} {
		if _, ok := d.records["release-tracking-a"].Data[key]; ok {
			t.Fatal("a refused run wrote")
		}
	}
}

func TestAChildWhoseOwnerWasNotStartedByPaCIsRefused(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	if _, err := s.Register(context.Background(), runGates, ns, parent, sastChild, false); err != nil {
		t.Fatal(err)
	}
	// The parent loses its PaC labels (or never had them: the store was written some other way).
	pmd := f.runs[parent]["metadata"].(map[string]any)
	pmd["labels"], pmd["annotations"] = map[string]any{}, map[string]any{}
	_, err := s.Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "not started by Pipelines-as-Code")

	// An owner that is not a gates- run at all, with a store under its name.
	f2, c2 := orchWorld()
	f2.runs[child]["metadata"].(map[string]any)["ownerReferences"] = []any{ownerRef(run, "run-uid", true)}
	_, err = orchSvc(f2, c2).Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "is not a gates- run")

	// The owner reference names the parent with a stale uid.
	f3, c3 := orchWorld()
	s3 := orchSvc(f3, c3)
	if _, err := s3.Register(context.Background(), runGates, ns, parent, sastChild, false); err != nil {
		t.Fatal(err)
	}
	f3.runs[child]["metadata"].(map[string]any)["ownerReferences"] = []any{ownerRef(parent, otherUID, true)}
	_, err = s3.Record(context.Background(), childComment, ns, child, false)
	wantRefused(t, err, "which is now uid")
}

func TestFanoutRunsAreUnchangedWithRegistrationsConfigured(t *testing.T) {
	f, c := orchWorld()
	a, err := orchSvc(f, c).Record(context.Background(), runner, ns, run, false)
	if err != nil || a.Outcome != Recorded || a.Gate != "sast" || a.Verdict != "success" {
		t.Fatalf("%+v %v", a, err)
	}
}

func TestGatePlanRecordsNAOnlyWhereTheStoredClassificationAgrees(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	// A config change that touched a values file: sast is n/a for it, values runs.
	s.Classifications = fakeClassifications{c: configPR("values")}
	pa, err := s.GatePlan(context.Background(), planner, ns, parent,
		PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast", "values"}}, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(pa.Verdicts) != 2 || pa.Sha != sha || pa.PullRequest != 12 {
		t.Fatalf("%+v", pa)
	}
	sastV, valuesV := pa.Verdicts[0], pa.Verdicts[1]
	if sastV.Outcome != Recorded || sastV.Verdict != NA {
		t.Fatalf("sast is n/a for a config change: %+v", sastV)
	}
	if valuesV.Outcome != Recorded || valuesV.Verdict != "failure" || !strings.HasPrefix(valuesV.Reason, MismatchReason) {
		t.Fatalf("an n/a claim that does not match the stored classification is a failure: %+v", valuesV)
	}
	d := f.records["release-tracking-a"].Data
	if d[key] != NA || d["gate.0123456789ab.values"] != "failure" || d[rkey] != "2026-11-20T11:49:00Z "+parent+" "+parentUID {
		t.Fatalf("the ledger: %v", d)
	}
	if pa.Ledger[key] != NA || pa.Ledger["gate.0123456789ab.values"] != "failure" {
		t.Fatalf("the answer's ledger: %v", pa.Ledger)
	}
	// Again: once per run.
	pa, err = s.GatePlan(context.Background(), planner, ns, parent,
		PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast"}}, false)
	if err != nil || pa.Verdicts[0].Outcome != AlreadyRecorded {
		t.Fatalf("%+v %v", pa, err)
	}
}

// A retest asks what the ledger says of every gate on this commit, with nothing to record (an image release has no n/a gate).
func TestGatePlanAnswersEveryGatesNewestVerdictOnTheHead(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	s.Classifications = fakeClassifications{c: configPR("manifest")}
	d := f.records["release-tracking-a"].Data
	d[key], d[rkey] = "success", "2026-11-20T11:40:00Z gates-first-sast-x "+otherUID
	d["gate.0123456789ab.sbom"], d["gateRun.0123456789ab.sbom"] = "failure", "2026-11-20T11:41:00Z gates-first-sbom-x "+otherUID
	d["gate.0123456789ab.qa"] = "success" // no marker: not known whose it is
	d["gate.ffffffffffff.values"], d["gateRun.ffffffffffff.values"] = "success", "2026-11-20T11:42:00Z gates-old-values-x "+otherUID
	pa, err := s.GatePlan(context.Background(), planner, ns, parent, PlanRequest{ChangeKind: "image-release", ClassificationSource: "api"}, false)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]HeadVerdict{
		"sast": {Verdict: "success", Run: "gates-first-sast-x", RunCreated: "2026-11-20T11:40:00Z"},
		"sbom": {Verdict: "failure", Run: "gates-first-sbom-x", RunCreated: "2026-11-20T11:41:00Z"},
	}
	if !reflect.DeepEqual(pa.HeadVerdicts, want) || len(pa.Ledger) != 0 || f.patches != 0 {
		t.Fatalf("%+v ledger %v patches %d", pa.HeadVerdicts, pa.Ledger, f.patches)
	}
	// What this call writes is in its answer, stamped with the gates- run.
	pa, err = s.GatePlan(context.Background(), planner, ns, parent, PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast"}}, false)
	if err != nil || pa.HeadVerdicts["sast"] != (HeadVerdict{Verdict: NA, Run: parent, RunCreated: "2026-11-20T11:49:00Z"}) {
		t.Fatalf("%+v %v", pa, err)
	}
	// A pull request without a release record has no ledger.
	f.records["release-tracking-a"].Data["prUrl"] = "https://github.com/example-org/gitops-shop/pull/999"
	pa, err = s.GatePlan(context.Background(), planner, ns, parent, PlanRequest{ChangeKind: "image-release", ClassificationSource: "api"}, false)
	if err != nil || pa.HeadVerdicts == nil || len(pa.HeadVerdicts) != 0 {
		t.Fatalf("%+v %v", pa, err)
	}
}

func TestGatePlanKeepsItsVerdictsWhenTheLedgerReadAfterThemFails(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	s.Classifications = fakeClassifications{c: configPR("manifest")}
	f.recordsFailAfterPatch = true
	pa, err := s.GatePlan(context.Background(), planner, ns, parent, PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast"}}, false)
	if err != nil || len(pa.Verdicts) != 1 || pa.Verdicts[0].Verdict != NA || pa.HeadVerdicts == nil || len(pa.HeadVerdicts) != 0 || f.patches != 1 {
		t.Fatalf("%+v %v patches %d", pa, err, f.patches)
	}
}

func TestGatePlanClaimsThatCannotBeCheckedAreFailures(t *testing.T) {
	for _, tc := range []struct {
		name string
		req  PlanRequest
		cls  fakeClassifications
	}{
		{"the plan says no-op, the store says config", PlanRequest{ChangeKind: "no-op", ClassificationSource: "api", NotApplicable: []string{"sast"}}, fakeClassifications{c: configPR("manifest")}},
		{"the plan fell back", PlanRequest{ChangeKind: "config", ClassificationSource: "fallback", NotApplicable: []string{"sast"}}, fakeClassifications{c: configPR("manifest")}},
		{"nothing stored", PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast"}}, fakeClassifications{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f, c := orchWorld()
			s := orchSvc(f, c)
			s.Classifications = tc.cls
			pa, err := s.GatePlan(context.Background(), planner, ns, parent, tc.req, false)
			if err != nil || pa.Verdicts[0].Verdict != "failure" || f.records["release-tracking-a"].Data[key] != "failure" {
				t.Fatalf("%+v %v", pa, err)
			}
		})
	}
}

func TestGatePlanOnlyFromThatRunsPlanPod(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	s.Classifications = fakeClassifications{c: configPR("manifest")}
	req := PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast"}}
	_, err := s.GatePlan(context.Background(), runGates, ns, parent, req, false)
	wantRefused(t, err, `"run-gates" task`)
	_, err = s.GatePlan(context.Background(), childComment, ns, parent, req, false)
	wantRefused(t, err, "may not record a gate plan")
	_, err = s.GatePlan(context.Background(), planner, ns, parent, PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"made-up"}}, false)
	var ng NotGate
	if !errors.As(err, &ng) {
		t.Fatalf("a gate not in the matrix: %v", err)
	}
	_, err = s.GatePlan(context.Background(), planner, ns, parent, PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast", "sast"}}, false)
	var inv Invalid
	if !errors.As(err, &inv) {
		t.Fatalf("a gate listed twice: %v", err)
	}
	if _, ok := f.records["release-tracking-a"].Data[key]; ok {
		t.Fatal("a refused plan wrote")
	}
}

func TestAGatesRunThatHasAPipelineRunOwnerIsNotAnOrchestrator(t *testing.T) {
	// A gates- run created by another run (an ownerReference to any PipelineRun) is never one PaC started: it may neither register
	// children nor record a plan, even from a pod with the right labels and PaC labels copied onto it.
	for _, ref := range []map[string]any{ownerRef("gates-elder", otherUID, true), ownerRef("gates-elder", otherUID, false)} {
		f, c := orchWorld()
		f.runs[parent]["metadata"].(map[string]any)["ownerReferences"] = []any{ref}
		s := orchSvc(f, c)
		s.Classifications = fakeClassifications{c: configPR("manifest")}
		_, err := s.Register(context.Background(), runGates, ns, parent, sastChild, false)
		var ng NotGate
		if !errors.As(err, &ng) || !strings.Contains(err.Error(), "has a PipelineRun owner") {
			t.Fatalf("Register: %v", err)
		}
		_, err = s.GatePlan(context.Background(), planner, ns, parent, PlanRequest{ChangeKind: "config", ClassificationSource: "api", NotApplicable: []string{"sast"}}, false)
		if !errors.As(err, &ng) || !strings.Contains(err.Error(), "has a PipelineRun owner") {
			t.Fatalf("GatePlan: %v", err)
		}
		if len(c.stores) != 0 || f.records["release-tracking-a"].Data[key] != "" {
			t.Fatal("an owned gates- run wrote")
		}
	}
}

// failingMatrix and failingChildren fail as the API server would, with a message naming cluster objects.
type failingMatrix struct{}

func (failingMatrix) Guardrails(context.Context) ([]byte, error) {
	return nil, errors.New(`configmaps "release-guardrails" is forbidden: User "system:serviceaccount:platform-system:glidepath-api" cannot get resource`)
}

type failingChildren struct{ fakeChildren }

func (*failingChildren) ChildStore(context.Context, string, string) (*corev1.ConfigMap, error) {
	return nil, errors.New(`etcdserver: request timed out reading /registry/configmaps/app-shop-cicd/gate-children-gates-x7k2p`)
}

func TestClusterErrorsAreLoggedNotReturned(t *testing.T) {
	f, c := orchWorld()
	s := orchSvc(f, c)
	s.Matrix = failingMatrix{}
	_, err := s.Register(context.Background(), runGates, ns, parent, sastChild, false)
	if err == nil || strings.Contains(err.Error(), "forbidden") || strings.Contains(err.Error(), "serviceaccount") {
		t.Fatalf("the client sees a generic message, not the API server's: %v", err)
	}
	f2, _ := orchWorld()
	s2 := orchSvc(f2, &fakeChildren{})
	s2.Children = &failingChildren{}
	_, err = s2.Register(context.Background(), runGates, ns, parent, sastChild, false)
	if err == nil || strings.Contains(err.Error(), "etcd") || strings.Contains(err.Error(), "/registry/") {
		t.Fatalf("the client sees a generic message, not the API server's: %v", err)
	}
	_, err = s2.Record(context.Background(), childComment, ns, child, false)
	if err == nil || strings.Contains(err.Error(), "etcd") {
		t.Fatalf("a child verdict too: %v", err)
	}
}

// Known case, by design of fanout mode (spec S-2 c): a PipelineRun created by someone other than PaC that copies a fanout gate run's
// PaC labels and annotations, has no original-prname of a gates- run, no PipelineRun owner and no registration, takes the fanout
// path and is judged by the existing fanout trust model (the comment-pr pod binding, the PaC labels on the run). glidepath-api cannot
// tell it from a run PaC started. GO-3's admission policy closes it: only the PaC controller may set pipelinesascode.tekton.dev/
// labels or annotations on a PipelineRun. This test pins the API's half: such a run is treated exactly as a fanout run is today, so
// when that policy lands nothing here changes.
func TestKnownCaseACopiedFanoutRunIsTheFanoutTrustModel(t *testing.T) {
	f, c := orchWorld()
	md := f.runs[run]["metadata"].(map[string]any)
	if _, has := md["ownerReferences"]; has {
		t.Fatal("the fanout fixture has no owner")
	}
	if mapOf(f.runs[run], "metadata", "labels")[pacOriginalPRName] != "" {
		t.Fatal("the copy carries no gates- original-prname")
	}
	a, err := orchSvc(f, c).Record(context.Background(), runner, ns, run, false)
	if err != nil || a.Outcome != Recorded {
		t.Fatalf("the fanout path, unchanged: %+v %v", a, err)
	}
}
