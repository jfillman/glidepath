// Package releases reads an app's release records: one release-tracking-<chain-id> ConfigMap per
// release to an upper environment, in the app's -cicd namespace (docs/admin/release-state.md).
// The shape, {name, data}, is the one Tower's readReleaseTracking returns, so Tower can shadow it.
// The fleet reads (ListAll, Events) are what Tower's Ops Wall and drift view read through its own
// Kubernetes proxy: every record cluster-wide with its namespace and labels, and the ReleaseStalled /
// ReleaseDrift Events Glidepath's sweeper writes about them.
package releases

import (
	"context"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

const Prefix = "release-tracking-"

var chainID = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,200}$`)

type Record struct {
	Name string            `json:"name"`
	Data map[string]string `json:"data"`
	// Clearance is the Clearance change this release was registered as (G-ARGO-6): the clearance-gate task writes
	// clearanceId and clearanceTree into the record, so Tower and the release packet join a release to its
	// clearance by id and never by guessing. Absent until the gate has registered the release's PR.
	Clearance *ClearanceRef `json:"clearance,omitempty"`
	// Origin is the build flow of the image this release carries, when it is a promotion or rollback whose origin was
	// resolved (docs/admin/api.md#promotion-lineage): the promotion keeps its own chain id, and this is the link back.
	Origin *OriginRef `json:"origin,omitempty"`
	// Reissue links a release whose PR was closed unmerged to the release that replaced it (docs/admin/release-state.md#reissue):
	// `of` is set on the new release (the chain it reissues), `by` on the old one (the chain that replaced it).
	Reissue *ReissueRef `json:"reissue,omitempty"`
	// Duration is Argo Rollouts 1.11's status.duration for this release, as the relay stored it (RO-5a). Always
	// present in the JSON: null when no fact has carried it (a 1.9/1.10 cluster), and each field null on its own
	// when the controller did not report it. Never zero for "not reported".
	Duration *Duration `json:"duration"`
}

// Duration is startedAt, finishedAt, manualPauseSeconds and completionStatus of the record's `duration*` keys.
// A nil field marshals to null.
type Duration struct {
	StartedAt          *string `json:"startedAt"`
	FinishedAt         *string `json:"finishedAt"`
	ManualPauseSeconds *int64  `json:"manualPauseSeconds"`
	CompletionStatus   *string `json:"completionStatus"`
}

// durationOf reads the relay's duration keys; nil when none is set. A malformed pause count is treated as not
// reported rather than as zero.
func durationOf(d map[string]string) *Duration {
	str := func(k string) *string {
		if v := d[k]; v != "" {
			return &v
		}
		return nil
	}
	out := Duration{StartedAt: str("durationStartedAt"), FinishedAt: str("durationFinishedAt"), CompletionStatus: str("durationCompletionStatus")}
	if v, err := strconv.ParseInt(d["durationManualPauseSeconds"], 10, 64); err == nil && v >= 0 {
		out.ManualPauseSeconds = &v
	}
	if out.StartedAt == nil && out.FinishedAt == nil && out.ManualPauseSeconds == nil && out.CompletionStatus == nil {
		return nil
	}
	return &out
}

// ReissueRef is reissueOf and reissuedBy of the record: chain ids.
type ReissueRef struct {
	Of string `json:"of,omitempty"`
	By string `json:"by,omitempty"`
}

// OriginRef is the flow that built a release's image: originChainId, originChainSlug and originTraceId of the record.
type OriginRef struct {
	ChainID   string `json:"chainId"`
	ChainSlug string `json:"chainSlug,omitempty"`
	TraceID   string `json:"traceId,omitempty"`
}

// ClearanceRef is the join key to Clearance: the change's id (GET /v1/clearances/{id}) and the manifest-tree digest
// it was registered for (the digest the attestation's manifest-tree subject carries).
type ClearanceRef struct {
	ID   string `json:"id"`
	Tree string `json:"tree,omitempty"`
}

// newRecord is the record for a ConfigMap's data, with its clearance join when the gate wrote one.
func newRecord(name string, d map[string]string) Record {
	d = data(d)
	r := Record{Name: name, Data: d, Duration: durationOf(d)}
	if id := d["clearanceId"]; id != "" {
		r.Clearance = &ClearanceRef{ID: id, Tree: d["clearanceTree"]}
	}
	if id := d["originChainId"]; id != "" {
		r.Origin = &OriginRef{ChainID: id, ChainSlug: d["originChainSlug"], TraceID: d["originTraceId"]}
	}
	if d["reissueOf"] != "" || d["reissuedBy"] != "" {
		r.Reissue = &ReissueRef{Of: d["reissueOf"], By: d["reissuedBy"]}
	}
	return r
}

type NotFound struct{ What string }

func (e NotFound) Error() string { return e.What }

type Invalid struct{ What string }

func (e Invalid) Error() string { return e.What }

type Reader struct{ CS kubernetes.Interface }

func data(d map[string]string) map[string]string {
	if d == nil {
		return map[string]string{}
	}
	return d
}

// List returns every release record of the app, all environments.
func (r Reader) List(ctx context.Context, namespace, app string) ([]Record, error) {
	return r.ListFrom(ctx, namespace, app, "")
}

// ListFrom is List limited to the releases that came from one build flow (originChainId = fromChain), when fromChain is
// not "": the promotions and rollbacks of the image that chain built. Bounded by the app's release records, which one
// label-selected list returns; the filter is on the record's own field.
func (r Reader) ListFrom(ctx context.Context, namespace, app, fromChain string) ([]Record, error) {
	if fromChain != "" && !chainID.MatchString(fromChain) {
		return nil, Invalid{fmt.Sprintf("invalid chain id '%s'", fromChain)}
	}
	list, err := r.CS.CoreV1().ConfigMaps(namespace).List(ctx, metav1.ListOptions{
		LabelSelector: "hangar.io/subcomponent=release-tracking,hangar.io/app=" + app,
	})
	if err != nil {
		return nil, err
	}
	out := []Record{}
	for _, cm := range list.Items {
		if fromChain != "" && cm.Data["originChainId"] != fromChain {
			continue
		}
		out = append(out, newRecord(cm.Name, cm.Data))
	}
	return out, nil
}

// ListEnv returns the app's records for one environment and cluster: the query Tower's glidepathRollback.ts
// readRecords makes (labels hangar.io/env and hangar.io/cluster). env and cluster must be valid label values; the
// caller checks.
func (r Reader) ListEnv(ctx context.Context, namespace, app, env, cluster string) ([]Record, error) {
	list, err := r.CS.CoreV1().ConfigMaps(namespace).List(ctx, metav1.ListOptions{
		LabelSelector: "hangar.io/subcomponent=release-tracking,hangar.io/app=" + app + ",hangar.io/env=" + env + ",hangar.io/cluster=" + cluster,
	})
	if err != nil {
		return nil, err
	}
	out := []Record{}
	for _, cm := range list.Items {
		out = append(out, newRecord(cm.Name, cm.Data))
	}
	return out, nil
}

// Get returns the record for one chain id.
func (r Reader) Get(ctx context.Context, namespace, app, chain string) (*Record, error) {
	if !chainID.MatchString(chain) {
		return nil, Invalid{fmt.Sprintf("invalid chain id '%s'", chain)}
	}
	cm, err := r.CS.CoreV1().ConfigMaps(namespace).Get(ctx, Prefix+chain, metav1.GetOptions{})
	if apierrors.IsNotFound(err) || (err == nil && cm.Labels["hangar.io/app"] != app) {
		return nil, NotFound{fmt.Sprintf("no release record %s%s for %s", Prefix, chain, app)}
	}
	if err != nil {
		return nil, err
	}
	rec := newRecord(cm.Name, cm.Data)
	return &rec, nil
}

// FleetRecord is a record with where it lives: the ConfigMap fields Tower's toReleaseRecord maps (it
// falls back to the hangar.io/app, env and cluster labels when data lacks them).
type FleetRecord struct {
	Name      string            `json:"name"`
	Namespace string            `json:"namespace"`
	Labels    map[string]string `json:"labels"`
	Data      map[string]string `json:"data"`
}

// ListAll returns every release record in namespace ("" = every namespace); with app, only that app's.
func (r Reader) ListAll(ctx context.Context, namespace, app string) ([]FleetRecord, error) {
	sel := "hangar.io/subcomponent=release-tracking"
	if app != "" {
		sel += ",hangar.io/app=" + app
	}
	list, err := r.CS.CoreV1().ConfigMaps(namespace).List(ctx, metav1.ListOptions{LabelSelector: sel})
	if err != nil {
		return nil, err
	}
	out := []FleetRecord{}
	for _, cm := range list.Items {
		out = append(out, FleetRecord{Name: cm.Name, Namespace: cm.Namespace, Labels: data(cm.Labels), Data: data(cm.Data)})
	}
	return out, nil
}

// EventReasons are the Events Glidepath writes about a record: the sweeper's stalled and drift checks
// (docs/admin/release-state.md).
var EventReasons = []string{"ReleaseStalled", "ReleaseDrift"}

// Event is one of them, as Tower's toReleaseEvent maps it.
type Event struct {
	Reason     string `json:"reason"`
	Namespace  string `json:"namespace"`
	RecordName string `json:"recordName"`
	Message    string `json:"message"`
	At         string `json:"at,omitempty"`
}

// Events returns the EventReasons Events about a release record in namespace ("" = every namespace):
// one list per reason (a field selector, so the API server filters), then only those whose involvedObject
// is a release-tracking- ConfigMap.
func (r Reader) Events(ctx context.Context, namespace string) ([]Event, error) {
	out := []Event{}
	for _, reason := range EventReasons {
		list, err := r.CS.CoreV1().Events(namespace).List(ctx, metav1.ListOptions{FieldSelector: "reason=" + reason})
		if err != nil {
			return nil, err
		}
		for _, e := range list.Items {
			// The selector already says so; checked again so the answer never depends on it.
			if e.Reason != reason || e.InvolvedObject.Kind != "ConfigMap" || !strings.HasPrefix(e.InvolvedObject.Name, Prefix) {
				continue
			}
			ns := e.InvolvedObject.Namespace
			if ns == "" {
				ns = e.Namespace
			}
			out = append(out, Event{Reason: e.Reason, Namespace: ns, RecordName: e.InvolvedObject.Name, Message: e.Message, At: eventAt(e)})
		}
	}
	return out, nil
}

// eventAt is when the event last happened: lastTimestamp, else eventTime (events.k8s.io writers), else
// firstTimestamp, else when the Event was created; "" when none is set.
func eventAt(e corev1.Event) string {
	var t time.Time
	switch {
	case !e.LastTimestamp.IsZero():
		t = e.LastTimestamp.Time
	case !e.EventTime.IsZero():
		t = e.EventTime.Time
	case !e.FirstTimestamp.IsZero():
		t = e.FirstTimestamp.Time
	case !e.CreationTimestamp.IsZero():
		t = e.CreationTimestamp.Time
	default:
		return ""
	}
	return t.UTC().Format(time.RFC3339)
}
