package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// RO-5a: Argo Rollouts 1.11 status.duration through the relay.

// durFactBody is factBody with status.duration spliced in (dur is the JSON object, "" = no field).
func durFactBody(releaseID, phase, dur string) string {
	b := factBody(releaseID, phase, 3, "3")
	if dur == "" {
		return b
	}
	return strings.Replace(b, `"currentPodHash":"h1"`, `"currentPodHash":"h1","duration":`+dur, 1)
}

func eventContent(t *testing.T, raw []byte) map[string]any {
	t.Helper()
	var ev struct {
		Subject struct {
			Content map[string]any `json:"content"`
		} `json:"subject"`
	}
	if err := json.Unmarshal(raw, &ev); err != nil {
		t.Fatal(err)
	}
	return ev.Subject.Content
}

func TestFactWithDurationIsRecordedAndEmitted(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	post(h, "example-prod", "Bearer tok", durFactBody(rel1, "Progressing", `{"rolloutStartedAt":"2026-12-23T10:00:00Z","manualPauseStartedAt":"2026-12-23T10:02:00Z"}`))
	rec := post(h, "example-prod", "Bearer tok", durFactBody(rel1, "Healthy",
		`{"rolloutStartedAt":"2026-12-23T10:00:00Z","finishedAt":"2026-12-23T10:05:30Z","totalManualPauseDurationSeconds":90,"completionStatus":"Promoted"}`))
	if rec.Code != 202 {
		t.Fatalf("code %d", rec.Code)
	}
	d := record1(t, h)
	if d["durationStartedAt"] != "2026-12-23T10:00:00Z" || d["durationFinishedAt"] != "2026-12-23T10:05:30Z" ||
		d["durationManualPauseSeconds"] != "90" || d["durationCompletionStatus"] != "Promoted" {
		t.Fatalf("duration not stored on the record: %v", d)
	}
	if len(*sent) != 2 {
		t.Fatalf("sent %d", len(*sent))
	}
	// the deploying event went out before the controller knew the outcome: it carries only what was known
	dep := eventContent(t, (*sent)[0])["duration"].(map[string]any)
	if dep["startedAt"] != "2026-12-23T10:00:00Z" || dep["finishedAt"] != nil || dep["manualPauseSeconds"] != nil || dep["completionStatus"] != nil {
		t.Errorf("deploying event duration: %v", dep)
	}
	ok := eventContent(t, (*sent)[1])["duration"].(map[string]any)
	if ok["startedAt"] != "2026-12-23T10:00:00Z" || ok["finishedAt"] != "2026-12-23T10:05:30Z" ||
		ok["manualPauseSeconds"] != float64(90) || ok["completionStatus"] != "Promoted" {
		t.Errorf("success event duration: %v", ok)
	}
}

// A 1.9.1 cluster sends no status.duration: accepted, no duration keys on the record, null in the event.
func TestFactWithoutDurationLeavesNullsNotZeros(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	post(h, "example-prod", "Bearer tok", durFactBody(rel1, "Progressing", ""))
	rec := post(h, "example-prod", "Bearer tok", durFactBody(rel1, "Healthy", ""))
	if rec.Code != 202 || len(*sent) != 2 {
		t.Fatalf("code %d, sent %d", rec.Code, len(*sent))
	}
	d := record1(t, h)
	for _, k := range []string{keyDurStartedAt, keyDurFinishedAt, keyDurManualPause, keyDurCompletion} {
		if _, has := d[k]; has {
			t.Errorf("record has %s=%q though no fact carried duration", k, d[k])
		}
	}
	for i, raw := range *sent {
		if v, has := eventContent(t, raw)["duration"]; !has || v != nil {
			t.Errorf("event %d duration = %v (present %v), want null", i, v, has)
		}
	}
}

func TestAbortedCompletionStatus(t *testing.T) {
	h, sent := newTestHandler(t, "emit")
	f := durFactBody(rel1, "Degraded", `{"rolloutStartedAt":"2026-12-23T10:00:00Z","finishedAt":"2026-12-23T10:03:00Z","totalManualPauseDurationSeconds":0,"completionStatus":"Aborted"}`)
	f = strings.Replace(f, `"phase":"Degraded"`, `"phase":"Degraded","abort":true`, 1)
	post(h, "example-prod", "Bearer tok", f)
	d := record1(t, h)
	if d["state"] != "aborted" || d["durationCompletionStatus"] != "Aborted" || d["durationFinishedAt"] != "2026-12-23T10:03:00Z" {
		t.Fatalf("aborted record: %v", d)
	}
	// an explicit zero pause is a reported zero, and is kept (distinct from absent)
	if d["durationManualPauseSeconds"] != "0" {
		t.Errorf("reported zero pause not kept: %q", d["durationManualPauseSeconds"])
	}
	var failure map[string]any
	for _, raw := range *sent {
		c := eventContent(t, raw)
		if c["outcome"] == "failure" {
			failure = c["duration"].(map[string]any)
		}
	}
	if failure == nil || failure["completionStatus"] != "Aborted" || failure["manualPauseSeconds"] != float64(0) {
		t.Errorf("failure event duration: %v", failure)
	}
}

// A later fact without the field must not erase what an earlier one reported.
func TestLaterFactWithoutDurationKeepsEarlierValues(t *testing.T) {
	h, _ := newTestHandler(t, "emit")
	post(h, "example-prod", "Bearer tok", durFactBody(rel1, "Progressing", `{"rolloutStartedAt":"2026-12-23T10:00:00Z"}`))
	post(h, "example-prod", "Bearer tok", durFactBody(rel1, "Progressing", ""))
	if d := record1(t, h); d["durationStartedAt"] != "2026-12-23T10:00:00Z" {
		t.Errorf("startedAt lost: %v", d)
	}
}

func TestReduceMergesDuration(t *testing.T) {
	var s relState
	f := mk("Progressing", "h1", false)
	n := int64(7)
	st, cs := "2026-12-23T10:00:00Z", "Promoted"
	f.Status.Duration = &factDuration{RolloutStartedAt: &st, TotalManualPauseDurationSeconds: &n, CompletionStatus: &cs}
	reduce(&s, f, t0)
	if s.Duration.StartedAt != st || s.Duration.ManualPauseSeconds == nil || *s.Duration.ManualPauseSeconds != 7 || s.Duration.CompletionStatus != cs {
		t.Errorf("duration: %+v", s.Duration)
	}
	reduce(&s, mk("Progressing", "h1", false), t0)
	if s.Duration.StartedAt != st {
		t.Errorf("a fact without duration cleared it: %+v", s.Duration)
	}
}

// Abort, then retry under the same release id: the record and the API's source keys must show the new start
// with no end, never the new start with the old "Aborted".
func TestAbortThenRetryClearsTheOldEnd(t *testing.T) {
	h, _ := newTestHandler(t, "emit")
	f := durFactBody(rel1, "Degraded", `{"rolloutStartedAt":"2026-12-23T10:00:00Z","finishedAt":"2026-12-23T10:03:00Z","totalManualPauseDurationSeconds":40,"completionStatus":"Aborted"}`)
	post(h, "example-prod", "Bearer tok", strings.Replace(f, `"phase":"Degraded"`, `"phase":"Degraded","abort":true`, 1))
	if d := record1(t, h); d["state"] != "aborted" || d["durationCompletionStatus"] != "Aborted" {
		t.Fatalf("not aborted: %v", d)
	}
	// retry with a fresh start and no end yet
	post(h, "example-prod", "Bearer tok", durFactBody(rel1, "Progressing", `{"rolloutStartedAt":"2026-12-23T11:00:00Z"}`))
	d := record1(t, h)
	if d["state"] != "progressing" || d["durationStartedAt"] != "2026-12-23T11:00:00Z" {
		t.Fatalf("retry not recorded: %v", d)
	}
	for _, k := range []string{keyDurFinishedAt, keyDurCompletion, keyDurManualPause} {
		if v, has := d[k]; has {
			t.Errorf("%s=%q survived the retry", k, v)
		}
	}
	// a retry fact that carries no duration at all (template not sending it) still drops the old end
	h2, _ := newTestHandler(t, "emit")
	post(h2, "example-prod", "Bearer tok", strings.Replace(f, `"phase":"Degraded"`, `"phase":"Degraded","abort":true`, 1))
	post(h2, "example-prod", "Bearer tok", durFactBody(rel1, "Progressing", ""))
	d2 := record1(t, h2)
	if _, has := d2[keyDurFinishedAt]; has {
		t.Errorf("old finishedAt survived a retry: %v", d2)
	}
	if _, has := d2[keyDurCompletion]; has {
		t.Errorf("old completionStatus survived a retry: %v", d2)
	}
}

// A new startedAt alone (no abort in between) is a new attempt too.
func TestChangedStartedAtIsANewAttempt(t *testing.T) {
	var s relState
	st1, st2, fin, cs := "2026-12-23T10:00:00Z", "2026-12-23T11:00:00Z", "2026-12-23T10:05:00Z", "Promoted"
	n := int64(5)
	f0 := mk("Progressing", "h1", false)
	f0.Status.Duration = &factDuration{RolloutStartedAt: &st1, FinishedAt: &fin, CompletionStatus: &cs, TotalManualPauseDurationSeconds: &n}
	reduce(&s, f0, t0)
	f := mk("Progressing", "h1", false)
	f.Status.Duration = &factDuration{RolloutStartedAt: &st2}
	reduce(&s, f, t0)
	if s.Duration.StartedAt != st2 || s.Duration.FinishedAt != "" || s.Duration.CompletionStatus != "" || s.Duration.ManualPauseSeconds != nil {
		t.Errorf("old attempt leaked into the new one: %+v", s.Duration)
	}
}

// A late fact naming an earlier attempt's start leaves the retry's duration alone.
func TestStaleAttemptFactIsIgnored(t *testing.T) {
	var s relState
	old, cur := "2026-12-23T10:00:00Z", "2026-12-23T11:00:00Z"
	fin, cs := "2026-12-23T10:03:00Z", "Aborted"
	f1 := mk("Progressing", "h1", false)
	f1.Status.Duration = &factDuration{RolloutStartedAt: &cur}
	reduce(&s, f1, t0)
	f2 := mk("Progressing", "h1", false)
	f2.Status.Duration = &factDuration{RolloutStartedAt: &old, FinishedAt: &fin, CompletionStatus: &cs}
	reduce(&s, f2, t0)
	if s.Duration.StartedAt != cur || s.Duration.FinishedAt != "" || s.Duration.CompletionStatus != "" {
		t.Errorf("stale fact overwrote the current attempt: %+v", s.Duration)
	}
}
