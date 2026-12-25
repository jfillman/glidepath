package main

import (
	"context"
	"errors"
	"reflect"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/kubernetes/fake"
	ktesting "k8s.io/client-go/testing"
)

const rel1 = "chain1:example-prod/staging"

func record1(t *testing.T, h *handler) map[string]string {
	t.Helper()
	cm, err := h.clientset.CoreV1().ConfigMaps("app-gate-api-cicd").Get(context.Background(), "release-tracking-chain1", metav1.GetOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return cm.Data
}

func TestStateIsPersistedOnTheRecord(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	post(h, "example-prod", "Bearer tok", factBody(rel1, "Progressing", 3, "3"))
	post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3"))
	d := record1(t, h)
	if d["state"] != "healthy" || d["podHash"] != "h1" || d["lastFactAt"] == "" || d["stateAt"] == "" {
		t.Fatalf("state not persisted: %v", d)
	}
	if d["emittedLive"] != "deployed-success,deploying" || d["emittedShadow"] != "" {
		t.Errorf("emitted set wrong: live=%q shadow=%q", d["emittedLive"], d["emittedShadow"])
	}
	if len(*sent) != 2 {
		t.Errorf("sent %d", len(*sent))
	}
	// the record keeps everything open-release-pr wrote
	if d["gitRevision"] != "abc123" || d["configJson"] == "" {
		t.Errorf("record lost its original keys: %v", d)
	}
}

func TestForwardFailureIsRetriedNotLost(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	fail := true
	h.forward = func(_ context.Context, b []byte) error {
		if fail {
			return errors.New("broker down")
		}
		*sent = append(*sent, b)
		return nil
	}
	if c := post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3")).Code; c != 502 {
		t.Fatalf("want 502 so the sender knows, got %d", c)
	}
	if d := record1(t, h); d["state"] != "" || d["emittedLive"] != "" {
		t.Fatalf("a failed forward must not mark the event as sent: %v", d)
	}
	fail = false // the heartbeat fact arrives later
	post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3"))
	if len(*sent) != 2 || record1(t, h)["state"] != "healthy" {
		t.Errorf("the retry must send both events and persist: sent=%d %v", len(*sent), record1(t, h))
	}
}

func TestShadowThenEmitSendsTheHistory(t *testing.T) {
	h, sent := newTestHandler(t, "")
	post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3"))
	if len(*sent) != 0 || record1(t, h)["emittedShadow"] == "" || record1(t, h)["emittedLive"] != "" {
		t.Fatalf("shadow must record under its own key: %v", record1(t, h))
	}
	live := &handler{clientset: h.clientset, factsMode: "emit", forward: h.forward}
	post(live, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3"))
	if len(*sent) != 2 {
		t.Errorf("flipping to emit must send what shadow only pretended to: sent %d", len(*sent))
	}
}

func TestNoPermissionToWriteStillEmits(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	h.clientset.(*fake.Clientset).PrependReactor("update", "configmaps", func(ktesting.Action) (bool, runtime.Object, error) {
		return true, nil, apierrors.NewForbidden(schema.GroupResource{Resource: "configmaps"}, "release-tracking-chain1", errors.New("no"))
	})
	if c := post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3")).Code; c != 202 || len(*sent) != 2 {
		t.Fatalf("an unwritable record must degrade to stateless, got %d sent=%d", c, len(*sent))
	}
}

func TestConflictReReadsAndRetries(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	conflicts := 1
	h.clientset.(*fake.Clientset).PrependReactor("update", "configmaps", func(ktesting.Action) (bool, runtime.Object, error) {
		if conflicts > 0 {
			conflicts--
			return true, nil, apierrors.NewConflict(schema.GroupResource{Resource: "configmaps"}, "release-tracking-chain1", errors.New("raced"))
		}
		return false, nil, nil
	})
	if c := post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3")).Code; c != 202 {
		t.Fatalf("code %d", c)
	}
	if record1(t, h)["state"] != "healthy" {
		t.Errorf("state not persisted after the retry: %v", record1(t, h))
	}
	// the first attempt's events went out before the conflict; the retry resends them with
	// the same ids, which downstream collapses
	ids := map[string]int{}
	for _, b := range *sent {
		ids[between(string(b), `"id":"`, `"`)]++
	}
	if len(ids) != 2 {
		t.Errorf("expected exactly the two event ids, got %v", ids)
	}
}

func TestDriftRaisesAnEventAndChangesNothing(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3"))
	n := len(*sent)
	drifted := strings.Replace(factBody(rel1, "Progressing", 4, "4"), `"currentPodHash":"h1"`, `"currentPodHash":"h2"`, 1)
	post(h, "example-prod", "Bearer tok", drifted)
	if len(*sent) != n {
		t.Errorf("drift must not emit a CDEvent")
	}
	if d := record1(t, h); d["state"] != "healthy" || !strings.Contains(d["drift"], "h1 -> h2") {
		t.Errorf("record: %v", d)
	}
	// the same edit keeps producing facts: still one Event
	post(h, "example-prod", "Bearer tok", strings.Replace(factBody(rel1, "Healthy", 5, "5"), `"currentPodHash":"h1"`, `"currentPodHash":"h2"`, 1))
	post(h, "example-prod", "Bearer tok", strings.Replace(factBody(rel1, "Progressing", 6, "6"), `"currentPodHash":"h1"`, `"currentPodHash":"h2"`, 1))
	evs, _ := h.clientset.CoreV1().Events("app-gate-api-cicd").List(context.Background(), metav1.ListOptions{})
	if len(evs.Items) != 1 || evs.Items[0].Reason != "ReleaseDrift" {
		t.Errorf("want one ReleaseDrift event, got %+v", evs.Items)
	}
}

func TestNewReleaseSupersedesTheOldOne(t *testing.T) {
	h, _ := newTestHandler(t, "emit")
	cs := h.clientset
	lbl := map[string]string{"hangar.io/subcomponent": "release-tracking", "hangar.io/app": "gate-api", "hangar.io/env": "staging", "hangar.io/cluster": "example-prod"}
	mkCM := func(name, state, prAt, relID string) *corev1.ConfigMap {
		return &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "app-gate-api-cicd", Labels: lbl},
			Data: map[string]string{"state": state, "prCreatedAt": prAt, "releaseId": relID,
				"appNamespace": "app-gate-api-cicd", "appName": "gate-api", "env": "staging", "cluster": "example-prod"}}
	}
	for _, cm := range []*corev1.ConfigMap{
		mkCM("release-tracking-old-healthy", "healthy", "2026-10-01T00:00:00Z", "old-healthy:example-prod/staging"),
		mkCM("release-tracking-old-proposed", "proposed", "2026-10-02T00:00:00Z", "old-proposed:example-prod/staging"),
		mkCM("release-tracking-newer", "merged", "2026-10-09T00:00:00Z", "newer:example-prod/staging"),
	} {
		if _, err := cs.CoreV1().ConfigMaps("app-gate-api-cicd").Create(context.Background(), cm, metav1.CreateOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	// label the fixture record chain1 the same way and give it a prCreatedAt in the middle
	c1, _ := cs.CoreV1().ConfigMaps("app-gate-api-cicd").Get(context.Background(), "release-tracking-chain1", metav1.GetOptions{})
	c1.Labels, c1.Data["prCreatedAt"], c1.Data["releaseId"] = lbl, "2026-10-05T00:00:00Z", rel1
	cs.CoreV1().ConfigMaps("app-gate-api-cicd").Update(context.Background(), c1, metav1.UpdateOptions{})

	post(h, "example-prod", "Bearer tok", factBody(rel1, "Progressing", 3, "3"))
	get := func(n string) map[string]string {
		cm, _ := cs.CoreV1().ConfigMaps("app-gate-api-cicd").Get(context.Background(), n, metav1.GetOptions{})
		return cm.Data
	}
	if d := get("release-tracking-old-healthy"); d["state"] != "superseded" || d["supersededBy"] != rel1 {
		t.Errorf("the older healthy release must be superseded by %s: %v", rel1, d)
	}
	if get("release-tracking-old-proposed")["state"] != "proposed" {
		t.Errorf("a proposal that never ran is stale, not superseded")
	}
	if get("release-tracking-newer")["state"] != "merged" {
		t.Errorf("a newer release must not be superseded by an older one")
	}
}

// Phase 4: a rollback release reaching healthy sends service.rolledback and marks the release it
// replaced rolled-back, but only one of the same app, environment and cluster.
func TestRollbackMarksTheReplacedRelease(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	cs := h.clientset
	ns := "app-gate-api-cicd"
	mk := func(name, app, relID string) {
		cs.CoreV1().ConfigMaps(ns).Create(context.Background(), &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns},
			Data: map[string]string{"state": "aborted", "releaseId": relID, "appNamespace": ns, "appName": app, "env": "staging", "cluster": "example-prod"}},
			metav1.CreateOptions{})
	}
	mk("release-tracking-bad", "gate-api", "bad:example-prod/staging")
	mk("release-tracking-other", "boarding-api", "other:example-prod/staging")
	c1, _ := cs.CoreV1().ConfigMaps(ns).Get(context.Background(), "release-tracking-chain1", metav1.GetOptions{})
	c1.Data["kind"], c1.Data["rollbackOf"], c1.Data["image"] = "rollback", "bad:example-prod/staging", "ghcr.io/o/gate-api:1.0.0-aaaaaaa"
	cs.CoreV1().ConfigMaps(ns).Update(context.Background(), c1, metav1.UpdateOptions{})

	post(h, "example-prod", "Bearer tok", factBody(rel1, "Progressing", 3, "3"))
	post(h, "example-prod", "Bearer tok", factBody(rel1, "Healthy", 3, "3"))
	get := func(n string) map[string]string {
		cm, _ := cs.CoreV1().ConfigMaps(ns).Get(context.Background(), n, metav1.GetOptions{})
		return cm.Data
	}
	if d := get("release-tracking-bad"); d["state"] != "rolled-back" || d["rolledBackBy"] != rel1 {
		t.Errorf("the replaced release must be rolled-back by %s: %v", rel1, d)
	}
	if d := get("release-tracking-chain1"); d["healthyAt"] == "" || d["state"] != "healthy" {
		t.Errorf("the rollback release itself: %v", d)
	}
	var types []string
	for _, b := range *sent {
		if strings.Contains(string(b), "service.rolledback") {
			types = append(types, "rolledback")
			if !strings.Contains(string(b), `"rollbackOf":"bad:example-prod/staging"`) {
				t.Errorf("rolledback event must name the release it replaced: %s", b)
			}
		}
	}
	if len(types) != 1 {
		t.Errorf("want one service.rolledback event, got %d of %d sent", len(types), len(*sent))
	}

	// A rollback record naming another app's release must not touch it.
	c1, _ = cs.CoreV1().ConfigMaps(ns).Get(context.Background(), "release-tracking-chain1", metav1.GetOptions{})
	h.markRolledBack(context.Background(), c1, "other:example-prod/staging", rel1)
	if get("release-tracking-other")["state"] != "aborted" {
		t.Errorf("another app's release was marked")
	}
}

// Argo Rollouts can send the same fact twice within milliseconds (seen on 1.9.1). For each phase of a release, a second
// identical post must change nothing: no further event, and the same record but for the time of the last fact.
func TestTheSameFactTwiceChangesNothing(t *testing.T) {
	aborted := strings.Replace(factBody(rel1, "Degraded", 3, "3"), `"status":{`, `"status":{"abort":true,"message":"RolloutAborted: aborted",`, 1)
	releases := map[string][]string{
		"promoted": {factBody(rel1, "Progressing", 3, "3"), factBody(rel1, "Paused", 3, "3"), factBody(rel1, "Healthy", 3, "3")},
		"aborted":  {factBody(rel1, "Progressing", 3, "3"), factBody(rel1, "Paused", 3, "3"), aborted},
	}
	for name, facts := range releases {
		t.Run(name, func(t *testing.T) {
			h, sent := newTestHandler(t, "emit")
			for i, f := range facts {
				if c := post(h, "example-prod", "Bearer tok", f).Code; c != 202 {
					t.Fatalf("fact %d: %d", i, c)
				}
				// The record keeps times to the second: move its stateAt back, so that a rewrite would show.
				cms := h.clientset.CoreV1().ConfigMaps("app-gate-api-cicd")
				cm, err := cms.Get(context.Background(), "release-tracking-chain1", metav1.GetOptions{})
				if err != nil {
					t.Fatal(err)
				}
				cm.Data["stateAt"] = "2026-10-05T10:00:01Z"
				if _, err := cms.Update(context.Background(), cm, metav1.UpdateOptions{}); err != nil {
					t.Fatal(err)
				}
				events, before := len(*sent), record1(t, h)
				if c := post(h, "example-prod", "Bearer tok", f).Code; c != 202 {
					t.Fatalf("fact %d again: %d", i, c)
				}
				after := record1(t, h)
				if len(*sent) != events {
					t.Errorf("fact %d again: %d more events", i, len(*sent)-events)
				}
				delete(before, "lastFactAt")
				delete(after, "lastFactAt")
				if !reflect.DeepEqual(before, after) {
					t.Errorf("fact %d again changed the record:\n%v\n%v", i, before, after)
				}
			}
			if len(*sent) != 2 {
				t.Errorf("want deploying and one outcome, got %d events", len(*sent))
			}
		})
	}
}
