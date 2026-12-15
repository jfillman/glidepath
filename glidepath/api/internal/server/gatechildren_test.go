package server

import (
	"context"
	"testing"
	"time"

	"github.com/glidepath/api/internal/gateverdict"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	dynfake "k8s.io/client-go/dynamic/fake"
	"k8s.io/client-go/kubernetes/fake"
)

const (
	gcParentUID = "11111111-1111-4111-8111-111111111111"
	gcChildUID  = "22222222-2222-4222-8222-222222222222"
	gcPath      = "/v1/apps/shop/pipelineruns/gates-abcde/children"
	gcPlanPath  = "/v1/apps/shop/pipelineruns/gates-abcde/gate-plan"
	orchToken   = "orch-system:serviceaccount:app-shop-cicd:gate-orchestrator"
)

// withGateChildren is a gates- run PaC started (gates-abcde), its run-gates TaskRun and pod, one child it created, and the
// release-guardrails matrix, on fake clients: the routes end to end through KubeStore.
func withGateChildren(t *testing.T) (*Server, *fake.Clientset) {
	s, done := newServer(t, map[string]bool{"tower *": true})
	t.Cleanup(done)
	ns := "app-shop-cicd"
	obj := func(o map[string]any) *unstructured.Unstructured { return &unstructured.Unstructured{Object: o} }
	parent := obj(map[string]any{"apiVersion": "tekton.dev/v1", "kind": "PipelineRun",
		"metadata": map[string]any{"name": "gates-abcde", "namespace": ns, "uid": gcParentUID, "creationTimestamp": "2026-10-25T11:55:00Z",
			"labels":      map[string]any{"pipelinesascode.tekton.dev/pull-request": "12"},
			"annotations": map[string]any{"pipelinesascode.tekton.dev/sha": gvSha, "pipelinesascode.tekton.dev/repo-url": "https://github.com/example-org/gitops-shop"}}})
	child := obj(map[string]any{"apiVersion": "tekton.dev/v1", "kind": "PipelineRun",
		"metadata": map[string]any{"name": "gates-abcde-sast", "namespace": ns, "uid": gcChildUID,
			"ownerReferences": []any{map[string]any{"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "name": "gates-abcde", "uid": gcParentUID, "controller": true}}}})
	tr := obj(map[string]any{"apiVersion": "tekton.dev/v1", "kind": "TaskRun",
		"metadata": map[string]any{"name": "gates-abcde-run-gates", "namespace": ns,
			"labels":          map[string]any{"tekton.dev/pipelineRun": "gates-abcde", "tekton.dev/pipelineTask": "run-gates"},
			"ownerReferences": []any{map[string]any{"apiVersion": "tekton.dev/v1", "kind": "PipelineRun", "name": "gates-abcde", "uid": gcParentUID}}},
		"status": map[string]any{"podName": "gates-abcde-run-gates-pod"}})
	gvr := func(r string) schema.GroupVersionResource {
		return schema.GroupVersionResource{Group: "tekton.dev", Version: "v1", Resource: r}
	}
	dyn := dynfake.NewSimpleDynamicClientWithCustomListKinds(runtime.NewScheme(),
		map[schema.GroupVersionResource]string{gvr("pipelineruns"): "PipelineRunList", gvr("taskruns"): "TaskRunList"}, parent, child, tr)
	cs := fake.NewSimpleClientset(
		&corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "gates-abcde-run-gates-pod", Namespace: ns, UID: types.UID("rg-pod-uid"),
			Labels: map[string]string{"tekton.dev/pipelineRun": "gates-abcde", "tekton.dev/pipelineTask": "run-gates",
				"tekton.dev/task": "gate-orchestrator-run-gates", "tekton.dev/memberOf": "tasks", "tekton.dev/taskRun": "gates-abcde-run-gates"}}},
		&corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: gateverdict.GuardrailsConfigMap, Namespace: gateverdict.GuardrailsNamespace},
			Data: map[string]string{gateverdict.GuardrailsKey: `{"v":1,"gates":[{"name":"sast","effective":{"image-release":"run"}},{"name":"values","effective":{"image-release":"run"}}]}`}},
	)
	k := gateverdict.KubeStore{Dyn: dyn, CS: cs}
	s.GateVerdict = &gateverdict.Service{Store: k, Matrix: k, Children: k, ServiceAccounts: []string{"pipeline-runner"},
		OrchestratorAccounts: []string{"gate-orchestrator"}, Now: func() time.Time { return now }}
	return s, cs
}

func TestGateChildRegistrationEndToEnd(t *testing.T) {
	s, cs := withGateChildren(t)
	body := `{"name":"gates-abcde-sast","uid":"` + gcChildUID + `","gate":"sast"}`
	code, out := postGV(t, s, gcPath, orchToken, body)
	if code != 200 || out["outcome"] != "registered" || out["store"] != "gate-children-gates-abcde" || out["gate"] != "sast" {
		t.Fatalf("%d %v", code, out)
	}
	if len(audiencesSeen) != 1 || audiencesSeen[0] != "glidepath-gate-orchestrator" {
		t.Fatalf("the TokenReview names the orchestrator audience: %v", audiencesSeen)
	}
	cm, err := cs.CoreV1().ConfigMaps("app-shop-cicd").Get(context.Background(), "gate-children-gates-abcde", metav1.GetOptions{})
	if err != nil || cm.Data["gates-abcde-sast"] != gcChildUID+" sast" || len(cm.OwnerReferences) != 1 ||
		cm.OwnerReferences[0].Name != "gates-abcde" || string(cm.OwnerReferences[0].UID) != gcParentUID || cm.Labels["hangar.io/subcomponent"] != "gate-children" {
		t.Fatalf("the store: %+v %v", cm, err)
	}
	if code, out := postGV(t, s, gcPath, orchToken, body); code != 200 || out["outcome"] != "already-registered" {
		t.Fatalf("a retry: %d %v", code, out)
	}
	if code, out := postGV(t, s, gcPath, orchToken, `{"name":"gates-abcde-sast","uid":"`+gcChildUID+`","gate":"values"}`); code != 409 || out["rule"] != "GP-GV-409" {
		t.Fatalf("a registered child under another gate: %d %v", code, out)
	}
}

func TestGateOrchestratorRouteRefusals(t *testing.T) {
	s, cs := withGateChildren(t)
	ok := `{"name":"gates-abcde-sast","uid":"` + gcChildUID + `","gate":"sast"}`
	cases := []struct {
		name, path, token, body string
		status                  int
		rule                    string
	}{
		{"no token", gcPath, "", ok, 401, "GP-AUTH-001"},
		{"a gate-verdict token", gcPath, "pod-system:serviceaccount:app-shop-cicd:gate-orchestrator", ok, 401, "GP-AUTH-002"},
		{"a default token", gcPath, "t-system:serviceaccount:app-shop-cicd:gate-orchestrator", ok, 401, "GP-AUTH-002"},
		{"another account", gcPath, "orch-system:serviceaccount:app-shop-cicd:pipeline-runner", ok, 403, "GP-GV-403"},
		{"an unknown field", gcPath, orchToken, `{"name":"gates-abcde-sast","uid":"` + gcChildUID + `","gate":"sast","pr":3}`, 400, "GP-API-400"},
		{"a malformed uid", gcPath, orchToken, `{"name":"gates-abcde-sast","uid":"u","gate":"sast"}`, 400, "GP-API-400"},
		{"a gate not in the matrix", gcPath, orchToken, `{"name":"gates-abcde-sast","uid":"` + gcChildUID + `","gate":"qa"}`, 422, "GP-GV-422"},
		{"gate-plan from the run-gates pod", gcPlanPath, orchToken, `{"changeKind":"no-op","classificationSource":"api","notApplicable":["sast"]}`, 403, "GP-GV-403"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			code, out := postGV(t, s, c.path, c.token, c.body)
			if code != c.status || out["rule"] != c.rule {
				t.Fatalf("got %d %v, want %d %s", code, out, c.status, c.rule)
			}
		})
	}
	if _, err := cs.CoreV1().ConfigMaps("app-shop-cicd").Get(context.Background(), "gate-children-gates-abcde", metav1.GetOptions{}); err == nil {
		t.Fatal("a refused registration wrote")
	}
	s.GateVerdict.Children = nil
	if code, out := postGV(t, s, gcPath, orchToken, ok); code != 503 {
		t.Fatalf("unconfigured: %d %v", code, out)
	}
}
