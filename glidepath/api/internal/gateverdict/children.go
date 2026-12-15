package gateverdict

// Orchestrated gates (hangar specs/glidepath-gate-orchestration/spec.md, GO-1 and S-2): one PaC PipelineRun per pull request, a
// gates- run of the catalog Pipeline gate-orchestrator, classifies the head once, records n/a for the gates that do not apply
// (POST .../pipelineruns/{gates-run}/gate-plan, GatePlan below), and starts each applicable gate as a child PipelineRun with an
// ownerReference to it. The gates- run's run-gates task registers each child it created (POST .../pipelineruns/{gates-run}/children,
// Register below) before the child can report; the child's comment-pr task then calls gate-verdict as in fanout mode.
//
// An ownerReference is set by whoever creates the object, and Kubernetes does not authenticate it, so it is never the proof. The
// proof is the registration: only the run-gates pod of a gates- run that PaC started can make one (the same pod binding as the
// verdict call, w8 section 3), and glidepath-api alone writes the store (the control plane's gate-children-writes policy). A child's
// verdict is accepted only when its name and uid were registered under its controlling owner; its gate comes from the
// registration, and its pull request, commit and repository from the PaC labels on that owner. Nothing is read from the child's
// own labels or params. The ownerReference must still name the parent (uid included), as a consistency check.
//
// The store is one ConfigMap per gates- run, gate-children-<gates-run>, in the app's -cicd namespace: one key per child name, value
// "<child uid> <gate>", write-once, at most MaxChildren keys. It has the gates- run as its only owner, so Kubernetes' garbage
// collector removes it with that run (PaC prunes old runs), and a later gates- run has its own.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"regexp"
	"slices"
	"strings"

	"github.com/glidepath/api/internal/auth"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
)

// OrchestratorAudience is the projected token's audience the gate-orchestrator routes (children, gate-plan) accept, and nothing else.
const OrchestratorAudience = "glidepath-gate-orchestrator"

const (
	// ParentPrefix: a gates- run is named from the generateName of the gitops template pull-request-gates.yaml (GO-4).
	ParentPrefix = "gates-"
	// The pipeline tasks and catalog Tasks of gate-orchestrator (GO-3) that may call each route.
	RegisterPipelineTask = "run-gates"
	RegisterTask         = "gate-orchestrator-run-gates"
	PlanPipelineTask     = "plan"
	PlanTask             = "gate-orchestrator-plan"
	// ChildStorePrefix + the gates- run's name is the registration store; labelled hangar.io/subcomponent=gate-children.
	ChildStorePrefix       = "gate-children-"
	ChildStoreSubcomponent = "gate-children"
	labelSubcomponent      = "hangar.io/subcomponent"
	labelGatesRun          = "glidepath.io/gates-run"
	pacOriginalPRName      = "pipelinesascode.tekton.dev/original-prname"
	// MaxChildren bounds one gates- run's registrations (the matrix has eleven gates today).
	MaxChildren = 64
	// maxPlanGates bounds one gate-plan call.
	maxPlanGates = 64
)

var (
	runNameRE = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)
	uidRE     = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	kindRE    = regexp.MustCompile(`^[a-z][a-z0-9-]{0,31}$`)
)

// Invalid: the request body is malformed (400).
type Invalid struct{ What string }

func (e Invalid) Error() string { return e.What }

// Conflict: the child's name is registered already, with another uid or gate (409).
type Conflict struct{ What string }

func (e Conflict) Error() string { return e.What }

// ChildStore is where registrations live: the gate-children-<gates-run> ConfigMaps of the app's -cicd namespace.
type ChildStore interface {
	ChildStore(ctx context.Context, ns, name string) (*corev1.ConfigMap, error)  // nil, nil when absent
	ChildStores(ctx context.Context, ns string) ([]corev1.ConfigMap, error)      // every registration store of ns
	CreateChildStore(ctx context.Context, ns string, cm *corev1.ConfigMap) error // ErrConflict when it exists
	// PatchChildStore merges data into the store if its resourceVersion is still rv (ErrConflict otherwise).
	PatchChildStore(ctx context.Context, ns, name, rv string, data map[string]string) error
}

// ChildRequest is the body of POST .../pipelineruns/{gates-run}/children.
type ChildRequest struct {
	Name string `json:"name"`
	UID  string `json:"uid"`
	Gate string `json:"gate"`
}

// Registration outcomes.
const (
	Registered        = "registered"
	AlreadyRegistered = "already-registered"
)

// Registration is what POST .../children returns.
type Registration struct {
	Outcome string `json:"outcome"`
	Parent  string `json:"parent"`
	Child   string `json:"child"`
	UID     string `json:"uid"`
	Gate    string `json:"gate"`
	Store   string `json:"store"`
	DryRun  bool   `json:"dryRun,omitempty"`
}

// PlanRequest is the body of POST .../pipelineruns/{gates-run}/gate-plan: the plan step's classification of the head and the gates
// it found not applicable. It is a claim, checked like a fanout run's classify step.
type PlanRequest struct {
	ChangeKind           string   `json:"changeKind"`
	ClassificationSource string   `json:"classificationSource"`
	NotApplicable        []string `json:"notApplicable"`
}

// PlanAnswer is what POST .../gate-plan returns: one gate-verdict answer per listed gate, in the order listed.
type PlanAnswer struct {
	Sha         string            `json:"sha"`
	PullRequest int               `json:"pullRequest"`
	PrURL       string            `json:"prUrl"`
	Verdicts    []*Answer         `json:"verdicts"`
	Ledger      map[string]string `json:"ledger"`
	// HeadVerdicts is every gate's newest ledger entry for this commit, read after the writes above, whether or not this call listed
	// the gate. The plan task skips a gate only when it says success here (a retest).
	HeadVerdicts map[string]HeadVerdict `json:"headVerdicts"`
	DryRun       bool                   `json:"dryRun,omitempty"`
}

// HeadVerdict is one gate's entry in the ledger: the verdict, and the run that recorded it (the gateRun marker beside it).
type HeadVerdict struct {
	Verdict    string `json:"verdict"`
	Run        string `json:"run"`
	RunCreated string `json:"runCreated"`
}

// owner is a run's controlling ownerReference.
type owner struct{ name, uid string }

// runOwner: ok when run has any PipelineRun ownerReference (it is a child, never a run PaC started); o is its one controlling
// ownerReference when that is a PipelineRun, else empty.
func runOwner(run map[string]any) (o owner, ok bool) {
	var controllers []map[string]any
	for _, r := range list(run, "metadata", "ownerReferences") {
		m, _ := r.(map[string]any)
		if m["kind"] == "PipelineRun" {
			ok = true
		}
		if c, _ := m["controller"].(bool); c {
			controllers = append(controllers, m)
		}
	}
	if len(controllers) == 1 && controllers[0]["kind"] == "PipelineRun" && strings.HasPrefix(fmt.Sprint(controllers[0]["apiVersion"]), "tekton.dev/") {
		o.name, _ = controllers[0]["name"].(string)
		o.uid, _ = controllers[0]["uid"].(string)
	}
	return o, ok
}

// orchestrator reads a gates- run's pull request and commit: NotGate when name is not a gates- run or PaC did not start it.
func orchestrator(run map[string]any, name string) (*Answer, error) {
	if !strings.HasPrefix(name, ParentPrefix) {
		return nil, NotGate{fmt.Sprintf("%s is not a %s run (the gate-orchestrator run of a pull request)", name, ParentPrefix)}
	}
	// PaC starts a gates- run from the gitops repository's .tekton file: it has no PipelineRun owner. One that has is a child of
	// something (a copy, or a run some other run created), never the orchestrator of a pull request.
	if _, owned := runOwner(run); owned {
		return nil, NotGate{fmt.Sprintf("%s has a PipelineRun owner: a gates- run Pipelines-as-Code started has none", name)}
	}
	a, err := derivePR(run)
	if err != nil {
		return nil, NotGate{fmt.Sprintf("%s was not started by Pipelines-as-Code for a pull request: %v", name, err)}
	}
	return a, nil
}

// storeOf: cm is the registration store of the gates- run name with uid (label, and that run its one owner).
func storeOf(cm *corev1.ConfigMap, name, uid string) bool {
	if cm.Labels[labelSubcomponent] != ChildStoreSubcomponent || len(cm.OwnerReferences) != 1 {
		return false
	}
	o := cm.OwnerReferences[0]
	return o.Kind == "PipelineRun" && o.Name == name && string(o.UID) == uid && uid != ""
}

// matrixGates is the set of gate names of the release-guardrails matrix.
func (s *Service) matrixGates(ctx context.Context) (map[string]bool, error) {
	if s.Matrix == nil {
		return nil, errors.New("the release-guardrails matrix is not configured on this glidepath-api")
	}
	raw, err := s.Matrix.Guardrails(ctx)
	if err != nil {
		return nil, s.hide("the release-guardrails matrix could not be read", err)
	}
	var m matrix
	if err := json.Unmarshal(raw, &m); err != nil || len(m.Gates) == 0 {
		return nil, errors.New("the release-guardrails matrix does not parse or lists no gates")
	}
	out := map[string]bool{}
	for _, g := range m.Gates {
		out[g.Name] = true
	}
	return out, nil
}

// Register records that child req.Name (uid req.UID) of the gates- run parent runs gate req.Gate, for caller c, the run-gates pod
// of that run. Write-once: the same registration again is already-registered; the name with another uid or gate is a Conflict.
func (s *Service) Register(ctx context.Context, c *auth.Caller, ns, parent string, req ChildRequest, dry bool) (*Registration, error) {
	switch {
	case !runNameRE.MatchString(req.Name):
		return nil, Invalid{fmt.Sprintf("name %q is not a PipelineRun name", req.Name)}
	case !uidRE.MatchString(req.UID):
		return nil, Invalid{fmt.Sprintf("uid %q is not a Kubernetes uid", req.UID)}
	case !gateRE.MatchString(req.Gate):
		return nil, Invalid{fmt.Sprintf("gate %q is not a gate name", req.Gate)}
	case req.Name == parent:
		return nil, Invalid{"a gates- run is not its own child"}
	}
	_, prun, err := s.callerTask(ctx, c, ns, parent, callerRule{
		accounts: s.OrchestratorAccounts, pipelineTask: RegisterPipelineTask, task: RegisterTask, memberOf: "tasks",
		what: "register a gate child run", who: "the run-gates task of that gates- run",
		token: "the projected token the run-gates Task mounts (audience " + OrchestratorAudience + ")",
	})
	if err != nil {
		return nil, err
	}
	if _, err := orchestrator(prun, parent); err != nil {
		return nil, err
	}
	gates, err := s.matrixGates(ctx)
	if err != nil {
		return nil, err
	}
	if !gates[req.Gate] {
		return nil, NotGate{fmt.Sprintf("gate %q is not in the release-guardrails matrix", req.Gate)}
	}
	puid := str(prun, "metadata", "uid")
	child, err := s.Store.PipelineRun(ctx, ns, req.Name)
	var nf NotFound
	if err != nil && !errors.As(err, &nf) {
		return nil, s.hide("the child PipelineRun could not be read", err)
	}
	if err != nil {
		return nil, err
	}
	if str(child, "metadata", "uid") != req.UID {
		return nil, NotGate{fmt.Sprintf("PipelineRun %s has uid %s, not %s", req.Name, str(child, "metadata", "uid"), req.UID)}
	}
	if o, _ := runOwner(child); o.name != parent || o.uid != puid {
		return nil, NotGate{fmt.Sprintf("PipelineRun %s's controlling ownerReference is not %s (uid %s)", req.Name, parent, puid)}
	}
	reg := &Registration{Parent: parent, Child: req.Name, UID: req.UID, Gate: req.Gate, Store: ChildStorePrefix + parent, DryRun: dry}
	entry := req.UID + " " + req.Gate
	for attempt := 1; ; attempt++ {
		cm, err := s.Children.ChildStore(ctx, ns, reg.Store)
		if err != nil {
			return nil, s.hide("the gate child registration store could not be read", err)
		}
		if cm != nil && !storeOf(cm, parent, puid) {
			return nil, NotGate{fmt.Sprintf("ConfigMap %s is not this %s run's registration store (an earlier run of the same name owns it; it goes with that run)", reg.Store, parent)}
		}
		if cm != nil {
			if v, ok := cm.Data[req.Name]; ok {
				if v != entry {
					return nil, Conflict{fmt.Sprintf("%s is registered already as %q: a registration never changes", req.Name, v)}
				}
				reg.Outcome = AlreadyRegistered
				return reg, nil
			}
			if len(cm.Data) >= MaxChildren {
				return nil, NotGate{fmt.Sprintf("%s has %d registered children, the most one gates- run may have", parent, MaxChildren)}
			}
		}
		if dry {
			reg.Outcome = Registered
			return reg, nil
		}
		if cm == nil {
			err = s.Children.CreateChildStore(ctx, ns, &corev1.ConfigMap{
				ObjectMeta: metav1.ObjectMeta{Name: reg.Store, Namespace: ns,
					Labels:          map[string]string{labelSubcomponent: ChildStoreSubcomponent, labelGatesRun: parent},
					OwnerReferences: []metav1.OwnerReference{{APIVersion: "tekton.dev/v1", Kind: "PipelineRun", Name: parent, UID: types.UID(puid)}}},
				Data: map[string]string{req.Name: entry},
			})
		} else {
			err = s.Children.PatchChildStore(ctx, ns, cm.Name, cm.ResourceVersion, map[string]string{req.Name: entry})
		}
		if err == nil {
			reg.Outcome = Registered
			return reg, nil
		}
		if !errors.Is(err, ErrConflict) || attempt == maxAttempts {
			return nil, s.hide("the gate child registration could not be written", err)
		}
	}
}

// deriveChild reads the pull request, commit and gate of child run, whose controlling owner is o: Refused unless o is a gates- run
// PaC started that registered run's name and uid.
func (s *Service) deriveChild(ctx context.Context, ns string, run map[string]any, o owner) (*Answer, error) {
	name, uid := str(run, "metadata", "name"), str(run, "metadata", "uid")
	if o.name == "" {
		return nil, Refused{fmt.Sprintf("run %s has a PipelineRun owner but not exactly one controlling ownerReference to a PipelineRun: not a registered gate child", name)}
	}
	if s.Children == nil {
		return nil, Refused{"run " + name + " is a child run, and this glidepath-api keeps no gate child registrations"}
	}
	if !strings.HasPrefix(o.name, ParentPrefix) {
		return nil, Refused{fmt.Sprintf("run %s's owner %s is not a %s run", name, o.name, ParentPrefix)}
	}
	parent, err := s.Store.PipelineRun(ctx, ns, o.name)
	var nf NotFound
	if errors.As(err, &nf) {
		return nil, Refused{fmt.Sprintf("run %s's owner %s does not exist", name, o.name)}
	}
	if err != nil {
		return nil, err
	}
	puid := str(parent, "metadata", "uid")
	if puid != o.uid {
		return nil, Refused{fmt.Sprintf("run %s's ownerReference names %s uid %s, which is now uid %s", name, o.name, o.uid, puid)}
	}
	cm, err := s.Children.ChildStore(ctx, ns, ChildStorePrefix+o.name)
	if err != nil {
		return nil, s.hide("the gate child registration store could not be read", err)
	}
	v, ok := "", false
	if cm != nil && storeOf(cm, o.name, puid) {
		v, ok = cm.Data[name]
	}
	if !ok {
		return nil, Refused{fmt.Sprintf("run %s was never registered by %s's run-gates task: an ownerReference alone proves nothing", name, o.name)}
	}
	f := strings.Fields(v)
	if len(f) != 2 || !gateRE.MatchString(f[1]) {
		return nil, Refused{fmt.Sprintf("the registration of %s does not parse", name)}
	}
	if f[0] != uid {
		return nil, Refused{fmt.Sprintf("%s was registered with uid %s; this run is uid %s: a run recreated under a registered name is not the registered child", name, f[0], uid)}
	}
	a, err := derivePR(parent)
	if err != nil {
		return nil, Refused{fmt.Sprintf("run %s's owner %s was not started by Pipelines-as-Code for a pull request: %v", name, o.name, err)}
	}
	a.Gate = f[1]
	a.Key = "gate." + a.Sha[:12] + "." + a.Gate
	return a, nil
}

// deriveFanout is derive for a run without a PipelineRun owner, after refusing one that wears a gates- run's labels or whose name a
// gates- run registered as its child: a copy of a parent's labels never makes a gate run.
func (s *Service) deriveFanout(ctx context.Context, ns string, run, tr map[string]any) (*Answer, error) {
	name := str(run, "metadata", "name")
	if strings.TrimSuffix(mapOf(run, "metadata", "labels")[pacOriginalPRName], "-")+"-" == ParentPrefix {
		return nil, Refused{fmt.Sprintf("run %s carries the labels of a %s run: a gates- run records no verdict of its own, and its children are known by registration", name, ParentPrefix)}
	}
	if s.Children != nil {
		stores, err := s.Children.ChildStores(ctx, ns)
		if err != nil {
			return nil, s.hide("the gate child registration stores could not be listed", err)
		}
		for _, cm := range stores {
			if _, ok := cm.Data[name]; ok {
				return nil, Refused{fmt.Sprintf("run %s is registered as a child in %s but has no controlling ownerReference to its gates- run", name, cm.Name)}
			}
		}
	}
	return derive(run, tr)
}

// GatePlan records n/a for each gate req lists, for caller c, the plan pod of the gates- run name. Each claim is checked as a fanout
// run's classify step is (checkClaims): n/a when glidepath-api's stored classification of the head and the release-guardrails matrix
// agree, else failure, "classification mismatch". Each gate is written as gate-verdict writes (once per run, never over a later run).
func (s *Service) GatePlan(ctx context.Context, c *auth.Caller, ns, name string, req PlanRequest, dry bool) (*PlanAnswer, error) {
	switch {
	case !kindRE.MatchString(req.ChangeKind):
		return nil, Invalid{fmt.Sprintf("changeKind %q is not a change kind", req.ChangeKind)}
	case !kindRE.MatchString(req.ClassificationSource):
		return nil, Invalid{fmt.Sprintf("classificationSource %q is not a classification source", req.ClassificationSource)}
	case len(req.NotApplicable) > maxPlanGates:
		return nil, Invalid{fmt.Sprintf("notApplicable lists %d gates, more than %d", len(req.NotApplicable), maxPlanGates)}
	}
	for i, g := range req.NotApplicable {
		if !gateRE.MatchString(g) {
			return nil, Invalid{fmt.Sprintf("notApplicable[%d] %q is not a gate name", i, g)}
		}
		if slices.Contains(req.NotApplicable[:i], g) {
			return nil, Invalid{fmt.Sprintf("notApplicable lists %s twice", g)}
		}
	}
	_, run, err := s.callerTask(ctx, c, ns, name, callerRule{
		accounts: s.OrchestratorAccounts, pipelineTask: PlanPipelineTask, task: PlanTask, memberOf: "tasks",
		what: "record a gate plan", who: "the plan task of that gates- run",
		token: "the projected token the plan Task mounts (audience " + OrchestratorAudience + ")",
	})
	if err != nil {
		return nil, err
	}
	base, err := orchestrator(run, name)
	if err != nil {
		return nil, err
	}
	gates, err := s.matrixGates(ctx)
	if err != nil {
		return nil, err
	}
	for _, g := range req.NotApplicable {
		if !gates[g] {
			return nil, NotGate{fmt.Sprintf("gate %q is not in the release-guardrails matrix", g)}
		}
	}
	pa := &PlanAnswer{Sha: base.Sha, PullRequest: base.PullRequest, PrURL: base.PrURL, Verdicts: []*Answer{}, Ledger: map[string]string{},
		HeadVerdicts: map[string]HeadVerdict{}, DryRun: dry}
	claim := []claim{{kind: req.ChangeKind, applicability: NA, source: req.ClassificationSource}}
	for _, g := range req.NotApplicable {
		a := &Answer{Gate: g, Sha: base.Sha, PullRequest: base.PullRequest, PrURL: base.PrURL, Key: "gate." + base.Sha[:12] + "." + g,
			Verdict: "success", Ledger: map[string]string{}, DryRun: dry}
		a.Verdict, a.Reason = s.checkClaims(ctx, ns, a, claim)
		if err := s.write(ctx, ns, name, stamp(run, name), a, dry, ""); err != nil {
			return nil, err
		}
		pa.Verdicts = append(pa.Verdicts, a)
		if a.Record != "" {
			pa.Ledger = a.Ledger
		}
	}
	recs, err := s.Store.Records(ctx, ns)
	if err != nil {
		// The verdicts are written: losing them here would turn accepted n/a gates into failed checks. An empty HeadVerdicts skips
		// nothing, so every applicable gate runs.
		_ = s.hide("the gate ledger could not be read for headVerdicts", err)
		return pa, nil
	}
	if rec := recordOf(recs, base.PrURL); rec != nil {
		pa.HeadVerdicts = headVerdicts(rec.Data, base.Sha)
	}
	return pa, nil
}

// headVerdicts is the ledger's entry of each gate for commit sha. There is one per gate, and it is the newest: write replaces it unless
// a run created later wrote it. An entry without a whole gateRun marker is left out: which run it is from is not known.
func headVerdicts(data map[string]string, sha string) map[string]HeadVerdict {
	out := map[string]HeadVerdict{}
	for k, v := range ledger(data, sha) {
		gate := strings.TrimPrefix(k, "gate."+sha[:12]+".")
		if f := strings.Fields(data["gateRun."+sha[:12]+"."+gate]); len(f) == 3 {
			out[gate] = HeadVerdict{Verdict: v, Run: f[1], RunCreated: f[0]}
		}
	}
	return out
}

// hide logs err, a cluster read or write that failed, and returns what for the client: the API server's message stays in the log
// (it can name objects and accounts the caller has no business seeing). The answer is 502, retryable.
func (s *Service) hide(what string, err error) error {
	log := s.Log
	if log == nil {
		log = slog.Default()
	}
	log.Error(what, "error", err.Error())
	return errors.New(what + "; retry (glidepath-api's log has the cause)")
}
