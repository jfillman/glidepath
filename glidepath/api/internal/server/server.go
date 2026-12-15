// Package server is glidepath-api's HTTP surface: api/openapi.yaml, served.
//
// Every /v1 call is authenticated (auth.Authenticate), resolved to the app's -cicd namespace, and
// authorized there (auth.Authorize) before any data is read or written. Every call writes one audit
// line to stdout: who, on whose behalf, which operation and tier, the decision and the status; a
// write adds what it wrote.
package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/glidepath/api/internal/apps"
	"github.com/glidepath/api/internal/auth"
	"github.com/glidepath/api/internal/changekind"
	"github.com/glidepath/api/internal/cicd"
	"github.com/glidepath/api/internal/environments"
	"github.com/glidepath/api/internal/events"
	"github.com/glidepath/api/internal/evidence"
	"github.com/glidepath/api/internal/explain"
	"github.com/glidepath/api/internal/gateverdict"
	"github.com/glidepath/api/internal/live"
	"github.com/glidepath/api/internal/metrics"
	"github.com/glidepath/api/internal/onboarding"
	"github.com/glidepath/api/internal/pipelineruns"
	"github.com/glidepath/api/internal/previews"
	"github.com/glidepath/api/internal/refprotection"
	"github.com/glidepath/api/internal/releases"
	"github.com/glidepath/api/internal/results"
	"github.com/glidepath/api/internal/testkube"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"
)

// Server holds the API's dependencies.
type Server struct {
	Auth     *auth.Auth
	Apps     *apps.Resolver
	Results  *results.Client
	Releases releases.Reader
	Evidence *evidence.Reader
	Tests    *testkube.Client
	Runs     *pipelineruns.Client
	Live     *live.Client // PipelineRuns, TaskRuns and step logs as the cluster holds them now
	LiveHub  *live.Hub    // GET /v1/apps/{app}/live/stream: one watch per namespace, shared by its viewers
	Envs     *environments.Client
	Previews *previews.Client // GET /v1/apps/{app}/previews
	Cicd     *cicd.Client     // POST /v1/apps/{app}/cicd/validations
	// POST /v1/apps/{app}/pipelineruns/{name}/gate-verdict: nil answers 503.
	GateVerdict *gateverdict.Service
	// GET /v1/apps/{app}/ref-protection: nil answers 503 (the route is registered but unconfigured).
	RefProtection *refprotection.Client
	// POST and GET /v1/apps/{app}/pulls/{n}/classification: nil answers 503.
	ChangeKind *changekind.Service
	// POST /v1/apps/{app}/onboarding/resync and POST /v1/onboarding/resync: nil answers 503.
	Onboarding *onboarding.Client
	Events     *events.Store // nil: no event routes
	Tap        http.Handler  // the broker's ClusterInterceptor glidepath-api-events (events.Tap)
	Peer       http.Handler  // the other replicas (events.PeerHandler)
	// Heartbeat is how often an idle event stream gets a comment line; ResumeGrace how far before a
	// Last-Event-ID a resume also replays (events.Resume).
	Heartbeat   time.Duration
	ResumeGrace time.Duration
	Contract    []byte
	Known       []explain.KnownFailure // the contract's knownFailures, compiled (explain.Load)
	Version     int                    // the contract's contractVersion
	Log         *slog.Logger
	Now         func() time.Time
	Metrics     *metrics.Metrics // nil: none recorded
}

// streamOps answer for as long as their viewer stays: counted, never timed.
var streamOps = map[string]bool{"streamLiveRuns": true, "streamEvents": true}

// op describes one operation, for authorization and the audit line.
type op struct {
	id          string
	tier        string
	resource    string // "" = any authenticated caller
	subresource string
	verb        string
	// queryApp: the app is the optional ?app= (GET /v1/events, the fleet reads), not a path segment.
	// Without it the caller is authorized cluster-wide (a SubjectAccessReview with no namespace).
	queryApp bool
}

type handler func(ctx context.Context, w http.ResponseWriter, r *http.Request, c *auth.Caller, app *apps.App) error

// Handler returns the routed http.Handler.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	mux.Handle("GET /v1/whoami", s.wrap(op{"whoami", "T0", "", "", "", false}, s.whoami))
	mux.Handle("GET /v1/contract", s.wrap(op{"getContract", "T0", "", "", "", false}, s.contract))
	mux.Handle("GET /v1/apps/{app}/runs", s.wrap(op{"listRuns", "T0", "runs", "", "list", false}, s.listRuns))
	mux.Handle("GET /v1/apps/{app}/runs/{result}", s.wrap(op{"getRun", "T0", "runs", "", "get", false}, s.getRun))
	mux.Handle("GET /v1/apps/{app}/runs/{result}/logs/{taskRun}", s.wrap(op{"getRunLog", "T0", "runs", "logs", "get", false}, s.getLog))
	mux.Handle("GET /v1/apps/{app}/runs/{result}/explain", s.wrap(op{"explainRun", "T0", "runs", "logs", "get", false}, s.explainRun))
	mux.Handle("GET /v1/apps/{app}/live", s.wrap(op{"listLiveRuns", "T0", "runs", "", "list", false}, s.listLiveRuns))
	mux.Handle("GET /v1/apps/{app}/live/stream", s.wrap(op{"streamLiveRuns", "T0", "runs", "", "list", false}, s.streamLiveRuns))
	mux.Handle("GET /v1/apps/{app}/live/taskruns/{taskRun}/logs/{container}", s.wrap(op{"getLiveLog", "T0", "runs", "logs", "get", false}, s.getLiveLog))
	mux.Handle("GET /v1/runs", s.wrap(op{"listFleetRuns", "T0", "runs", "", "list", true}, s.listFleetRuns))
	mux.Handle("GET /v1/live", s.wrap(op{"listFleetLiveRuns", "T0", "runs", "", "list", true}, s.listFleetLiveRuns))
	mux.Handle("GET /v1/live/taskruns", s.wrap(op{"listFleetLiveTaskRuns", "T0", "runs", "", "list", true}, s.listFleetLiveTaskRuns))
	mux.Handle("GET /v1/releases", s.wrap(op{"listFleetReleases", "T0", "releases", "", "list", true}, s.listFleetReleases))
	mux.Handle("GET /v1/releases/events", s.wrap(op{"listFleetReleaseEvents", "T0", "releases", "", "list", true}, s.listFleetReleaseEvents))
	mux.Handle("GET /v1/apps/{app}/releases", s.wrap(op{"listReleases", "T0", "releases", "", "list", false}, s.listReleases))
	mux.Handle("GET /v1/apps/{app}/releases/runs/{name}", s.wrap(op{"getReleaseRun", "T0", "releases", "", "get", false}, s.getReleaseRun))
	mux.Handle("GET /v1/apps/{app}/releases/reissuable", s.wrap(op{"listReissuableReleases", "T0", "releases", "", "list", false}, s.listReissuable))
	mux.Handle("GET /v1/apps/{app}/releases/{chainId}", s.wrap(op{"getRelease", "T0", "releases", "", "get", false}, s.getRelease))
	mux.Handle("GET /v1/apps/{app}/evidence", s.wrap(op{"getEvidence", "T0", "evidence", "", "get", false}, s.getEvidence))
	mux.Handle("GET /v1/apps/{app}/tests", s.wrap(op{"listTests", "T0", "tests", "", "list", false}, s.listTests))
	mux.Handle("GET /v1/apps/{app}/tests/{id}/report", s.wrap(op{"getTestReport", "T0", "tests", "", "get", false}, s.getTestReport))
	mux.Handle("POST /v1/apps/{app}/pipelineruns/{name}/rerun", s.wrap(op{"rerunRun", "T1", "runs", "", "rerun", false}, s.rerunRun))
	mux.Handle("POST /v1/apps/{app}/pipelineruns/{name}/cancel", s.wrap(op{"cancelRun", "T1", "runs", "", "cancel", false}, s.cancelRun))
	mux.Handle("GET /v1/apps/{app}/previews", s.wrap(op{"listPreviews", "T0", "environments", "", "list", false}, s.listPreviews))
	mux.Handle("GET /v1/apps/{app}/environments", s.wrap(op{"listEnvironments", "T0", "environments", "", "list", false}, s.listEnvironments))
	mux.Handle("GET /v1/apps/{app}/environments/{env}/rollback-plan", s.wrap(op{"getRollbackPlan", "T0", "environments", "", "get", false}, s.getRollbackPlan))
	mux.Handle("POST /v1/apps/{app}/environments/{env}/promote", s.wrap(op{"promoteEnvironment", "T2", "environments", "", "promote", false}, s.promoteEnvironment))
	mux.Handle("POST /v1/apps/{app}/releases/{chainId}/reissue", s.wrap(op{"reissueRelease", "T2", "environments", "", "promote", false}, s.reissueRelease))
	mux.Handle("POST /v1/apps/{app}/environments/{env}/rollback", s.wrap(op{"rollbackEnvironment", "T2", "environments", "", "rollback", false}, s.rollbackEnvironment))
	mux.Handle("GET /v1/events", s.wrap(op{"streamEvents", "T0", "events", "", "list", true}, s.streamEvents))
	mux.Handle("GET /v1/events/recent", s.wrap(op{"listRecentEvents", "T0", "events", "", "list", true}, s.listRecentEvents))
	// Only the comment-pr pod of the gate's own run, with a token for audience glidepath-gate-verdict (internal/gateverdict).
	mux.Handle("POST /v1/apps/{app}/pipelineruns/{name}/gate-verdict", s.wrapWith(op{"recordGateVerdict", "T1", "", "", "", false},
		func(r *http.Request) (*auth.Caller, error) {
			return s.Auth.AuthenticateAudience(r, gateverdict.Audience)
		}, s.recordGateVerdict))
	// Orchestrated gates (GO-1): only the run-gates (children) or plan (gate-plan) pod of the gates- run {name}, with a token for
	// audience glidepath-gate-orchestrator (internal/gateverdict/children.go).
	mux.Handle("POST /v1/apps/{app}/pipelineruns/{name}/children", s.wrapWith(op{"registerGateChild", "T1", "", "", "", false},
		func(r *http.Request) (*auth.Caller, error) {
			return s.Auth.AuthenticateAudience(r, gateverdict.OrchestratorAudience)
		}, s.registerGateChild))
	mux.Handle("POST /v1/apps/{app}/pipelineruns/{name}/gate-plan", s.wrapWith(op{"recordGatePlan", "T1", "", "", "", false},
		func(r *http.Request) (*auth.Caller, error) {
			return s.Auth.AuthenticateAudience(r, gateverdict.OrchestratorAudience)
		}, s.recordGatePlan))
	// The change kind of a gitops pull request's head, computed once and stored write-once (internal/changekind). POST stores on the
	// first ask; a gate's task account (and nothing a reader holds) may ask for that with create.
	mux.Handle("POST /v1/apps/{app}/pulls/{n}/classification", s.wrap(op{"classifyPullRequest", "T0", "classifications", "", "create", false}, s.classifyPullRequest))
	mux.Handle("GET /v1/apps/{app}/pulls/{n}/classification", s.wrap(op{"getPullRequestClassification", "T0", "classifications", "", "get", false}, s.getPullRequestClassification))
	// Platform-admin (verb resync on onboarding): starts the app's resync-onboarding run, whose pull request a person merges (internal/onboarding).
	mux.Handle("POST /v1/apps/{app}/onboarding/resync", s.wrap(op{"resyncOnboarding", "T2", "onboarding", "", "resync", false}, s.resyncOnboarding))
	mux.Handle("POST /v1/onboarding/resync", s.wrap(op{"resyncFleetOnboarding", "T2", "onboarding", "", "resync", false}, s.resyncFleet))
	mux.Handle("GET /v1/apps/{app}/ref-protection", s.wrap(op{"getRefProtection", "T0", "refprotection", "", "get", false}, s.getRefProtection))
	// A POST that writes nothing: T0, so a delegate needs no on-behalf-of and the audit line has no dryRun.
	mux.Handle("POST /v1/apps/{app}/cicd/validations", s.wrap(op{"validateCicd", "T0", "cicd", "", "validate", false}, s.validateCicd))
	// Not /v1: the broker's interceptor call and the replicas' fan-out. Each authenticates its caller
	// itself (internal/events), since anything in the cluster can reach this port.
	if s.Tap != nil {
		mux.Handle("POST /internal/events/tap", s.Tap)
	}
	if s.Peer != nil {
		mux.Handle(events.PeerPath, s.Peer)
	}
	return mux
}

type apiError struct {
	Error string `json:"error"`
	Rule  string `json:"rule,omitempty"`
	Hint  string `json:"hint,omitempty"`
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

// classify maps an error to a status and body. Unknown errors are 502: the API's own sources
// (the API server, Tekton Results, GHCR, Rekor, Testkube) failed, which is what Tower's routes
// answer too.
func classify(err error) (int, apiError) {
	if e, ok := auth.AsError(err); ok {
		return e.Status, apiError{e.Msg, e.Rule, e.Hint}
	}
	var (
		appNF  apps.NotFound
		appInv apps.Invalid
		resNF  results.NotFound
		noLog  results.NoLog
		resInv results.Invalid
		relNF  releases.NotFound
		relInv releases.Invalid
		evInv  evidence.Invalid
		tkNF   testkube.NotFound
		tkInv  testkube.Invalid
		prNF   pipelineruns.NotFound
		prInv  pipelineruns.Invalid
		prConf pipelineruns.Conflict
		prRef  pipelineruns.Refused
		envInv environments.Invalid
		envRef environments.Refused
		evQ    events.Invalid
		lvNF   live.NotFound
		lvInv  live.Invalid
		lvGone live.Gone
		ciInv  cicd.Invalid
		rpInv  refprotection.Invalid
		gvNF   gateverdict.NotFound
		gvRef  gateverdict.Refused
		gvNot  gateverdict.NotGate
		gvInv  gateverdict.Invalid
		gvConf gateverdict.Conflict
		ckInv  changekind.Invalid
		ckNF   changekind.NotFound
		ckRef  changekind.Refused
	)
	var pgInv pageInvalid
	switch {
	case errors.As(err, &pgInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", "page with limit, then pass the answer's continue back with the same limit"}
	case errors.As(err, &ckInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.As(err, &ckNF):
		return http.StatusNotFound, apiError{err.Error(), "GP-API-404", ""}
	case errors.As(err, &ckRef):
		return http.StatusUnprocessableEntity, apiError{err.Error(), "GP-API-422", ckRef.Hint}
	case errors.As(err, &gvRef):
		return http.StatusForbidden, apiError{err.Error(), "GP-GV-403", "only the one pod the route names asks (gate-verdict: the comment-pr task of the gate's own run; children and gate-plan: the run-gates and plan tasks of the gates- run), with the token its Task mounts (docs/admin/api.md, Gate verdicts)"}
	case errors.As(err, &gvInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.As(err, &gvConf):
		return http.StatusConflict, apiError{err.Error(), "GP-GV-409", "a registration never changes; register the child under its own name and uid"}
	case errors.As(err, &gvNot):
		return http.StatusUnprocessableEntity, apiError{err.Error(), "GP-GV-422", "nothing is recorded for this run; retrying won't help"}
	case errors.As(err, &gvNF):
		return http.StatusNotFound, apiError{err.Error(), "GP-API-404", ""}
	case errors.As(err, &rpInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.As(err, &ciInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.Is(err, live.ErrBusy):
		return http.StatusServiceUnavailable, apiError{err.Error(), "GP-API-503", "this replica serves its maximum number of live streams; retry, or poll GET /v1/apps/{app}/live"}
	case errors.As(err, &lvGone):
		return http.StatusNotFound, apiError{err.Error(), "GP-API-404", "a finished run's release record stays: GET /v1/apps/{app}/releases"}
	case errors.Is(err, events.ErrBusy):
		return http.StatusServiceUnavailable, apiError{err.Error(), "GP-API-503", "this replica serves its maximum number of event streams; retry, or read GET /v1/events/recent"}
	case errors.As(err, &evQ):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.As(err, &envInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.As(err, &envRef):
		return http.StatusUnprocessableEntity, apiError{err.Error(), "GP-API-422", envRef.Hint}
	case errors.As(err, &lvNF):
		return http.StatusNotFound, apiError{err.Error(), "GP-LIVE-404", "the cluster no longer has (or doesn't have yet) that TaskRun or its pod; a finished run's log is archived: GET /v1/apps/{app}/runs/{result}/logs/{taskRun}"}
	case errors.As(err, &lvInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.As(err, &noLog):
		return http.StatusNotFound, apiError{err.Error(), "GP-LOG-404", "the run exists; Results stored no log for this TaskRun (docs/admin/tekton-results.md)"}
	case errors.As(err, &appNF):
		return http.StatusNotFound, apiError{err.Error(), "GP-API-404", ""}
	case errors.As(err, &resNF), errors.As(err, &relNF), errors.As(err, &tkNF), errors.As(err, &prNF):
		return http.StatusNotFound, apiError{err.Error(), "GP-API-404", ""}
	case errors.As(err, &appInv), errors.As(err, &resInv), errors.As(err, &relInv), errors.As(err, &evInv), errors.As(err, &tkInv), errors.As(err, &prInv):
		return http.StatusBadRequest, apiError{err.Error(), "GP-API-400", ""}
	case errors.As(err, &prConf):
		return http.StatusConflict, apiError{err.Error(), "GP-API-409", "send a new Idempotency-Key"}
	case errors.As(err, &prRef):
		return http.StatusUnprocessableEntity, apiError{err.Error(), "GP-API-422",
			"an admission policy (glidepath-api-pipelinerun-shape) or glidepath-api's own RBAC refused it; retrying won't help"}
	}
	return http.StatusBadGateway, apiError{err.Error(), "GP-API-502", "a source Glidepath reads (the API server, Tekton Results, GHCR, Rekor, Testkube, GitHub or the token broker) failed; retry"}
}

type recorder struct {
	http.ResponseWriter
	status int
	audit  []any // what a write adds to its audit line
}

// note adds key/value pairs to the call's audit line.
func note(w http.ResponseWriter, kv ...any) {
	if r, ok := w.(*recorder); ok {
		r.audit = append(r.audit, kv...)
	}
}

func (r *recorder) WriteHeader(s int) { r.status = s; r.ResponseWriter.WriteHeader(s) }

// Unwrap lets http.ResponseController reach the connection (an event stream flushes).
func (r *recorder) Unwrap() http.ResponseWriter { return r.ResponseWriter }

func (s *Server) wrap(o op, h handler) http.Handler {
	return s.wrapWith(o, s.Auth.Authenticate, h)
}

// wrapWith is wrap with its own authentication (a route that takes only a token minted for its audience).
func (s *Server) wrapWith(o op, authenticate func(*http.Request) (*auth.Caller, error), h handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		done := s.Metrics.Start(o.id, o.tier, streamOps[o.id])
		// The call's span (tracing.Handler's) is named for the operation; its trace id goes back to the caller and
		// into the audit line, the two places someone starts looking from.
		span := trace.SpanFromContext(r.Context())
		traceID := ""
		if sc := span.SpanContext(); sc.IsValid() {
			traceID = sc.TraceID().String()
			w.Header().Set("X-Glidepath-Trace-Id", traceID)
			span.SetName(o.id)
		}
		rec := &recorder{ResponseWriter: w, status: http.StatusOK}
		write := o.tier != "T0"
		var caller *auth.Caller
		decision := "allow"
		appName := r.PathValue("app")
		if o.queryApp {
			appName = r.URL.Query().Get("app")
		}
		err := func() error {
			c, err := authenticate(r)
			if err != nil {
				return err
			}
			caller = c
			// The delegate is trusted to have checked the person (Tower's owner permission), so a write
			// it makes must say who that was.
			if write && c.Delegate && c.OnBehalfOf == "" {
				return &auth.Error{Status: http.StatusBadRequest, Rule: "GP-AUTH-004",
					Msg: "a delegate's write must name the person", Hint: "send " + auth.HeaderOnBehalf}
			}
			var app *apps.App
			if appName != "" {
				if app, err = s.Apps.Resolve(r.Context(), appName); err != nil {
					// Say "no such app" only to a caller who could read it if it existed.
					var nf apps.NotFound
					if errors.As(err, &nf) && o.resource != "" {
						if aerr := s.Auth.Authorize(r.Context(), c, o.verb, o.resource, o.subresource, "app-"+appName+"-cicd", ""); aerr != nil {
							return aerr
						}
					}
					return err
				}
			}
			if o.resource != "" {
				ns := ""
				if app != nil {
					ns = app.Namespace
				}
				if err := s.Auth.Authorize(r.Context(), c, o.verb, o.resource, o.subresource, ns, ""); err != nil {
					if e, ok := auth.AsError(err); ok && ns == "" {
						e.Msg = fmt.Sprintf("%s may not %s %s.%s cluster-wide", c.User, o.verb, o.resource, auth.Group)
						if write {
							e.Hint = "ask for one app (/v1/apps/<app>/...) where the form exists, or bind the role for " + o.resource + " cluster-wide"
						} else {
							e.Hint = "pass app=<app> to read one app's " + o.resource + ", or bind glidepath-api-reader cluster-wide (the chart's api.readers)"
						}
					}
					return err
				}
			}
			return h(r.Context(), rec, r, c, app)
		}()
		if err != nil {
			status, body := classify(err)
			if status == http.StatusUnauthorized || status == http.StatusForbidden {
				decision = "deny"
			}
			if r.Context().Err() != nil {
				// The caller went away (Tower's poll aborted, a viewer closed the tab): there is no one to answer, and it
				// is not the API failing.
				rec.status = metrics.StatusClientClosed
			} else {
				writeJSON(rec, status, body)
			}
		}
		done(rec.status, decision)
		span.SetAttributes(attribute.String("glidepath.op", o.id), attribute.String("glidepath.tier", o.tier),
			attribute.String("glidepath.app", appName), attribute.String("glidepath.decision", decision))
		if caller != nil {
			span.SetAttributes(attribute.String("glidepath.caller", caller.User), attribute.String("glidepath.on_behalf_of", caller.OnBehalfOf))
		}
		if err != nil {
			span.RecordError(err)
			if rec.status >= 500 {
				span.SetStatus(codes.Error, err.Error())
			}
		}
		attrs := []any{"op", o.id, "tier", o.tier, "app", appName, "decision", decision, "status", rec.status,
			"ms", time.Since(start).Milliseconds()}
		if traceID != "" {
			attrs = append(attrs, "traceId", traceID)
		}
		if caller != nil {
			attrs = append(attrs, "caller", caller.User, "onBehalfOf", caller.OnBehalfOf)
		}
		if write {
			dry, _ := dryRun(r)
			attrs = append(attrs, "name", r.PathValue("name"), "dryRun", dry)
		}
		// What the handler noted (a write's effect; a validation's verdict), whatever the tier.
		attrs = append(attrs, rec.audit...)
		if err != nil {
			attrs = append(attrs, "error", err.Error())
		}
		s.Log.Info("audit", attrs...)
	})
}

// window reads sinceHours (1..744, default 24) and limit (1..1000, default 100): the same bounds
// Tower's pipeline-history routes use, so a shadowed call asks the same question.
func (s *Server) window(r *http.Request) (time.Time, int) {
	clamp := func(v, lo, hi, def int) int {
		if v == 0 {
			return def
		}
		return max(lo, min(hi, v))
	}
	h, _ := strconv.Atoi(r.URL.Query().Get("sinceHours"))
	l, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	return s.Now().Add(-time.Duration(clamp(h, 1, 24*31, 24)) * time.Hour), clamp(l, 1, 1000, 100)
}

func (s *Server) whoami(_ context.Context, w http.ResponseWriter, _ *http.Request, c *auth.Caller, _ *apps.App) error {
	writeJSON(w, http.StatusOK, c)
	return nil
}

func (s *Server) contract(_ context.Context, w http.ResponseWriter, _ *http.Request, _ *auth.Caller, _ *apps.App) error {
	w.Header().Set("Content-Type", "application/json")
	w.Write(s.Contract)
	return nil
}

func (s *Server) listRuns(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	since, limit := s.window(r)
	if r.URL.Query().Get("view") == "full" {
		runs, err := s.Results.Runs(ctx, app.Namespace, since, app.Created, limit)
		if err != nil {
			return err
		}
		writeJSON(w, http.StatusOK, map[string]any{"runs": runs})
		return nil
	}
	rows, err := s.Results.List(ctx, app.Namespace, since, app.Created, limit)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"runs": rows})
	return nil
}

func (s *Server) getRun(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	run, err := s.Results.Get(ctx, app.Namespace, r.PathValue("result"))
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, run)
	return nil
}

func (s *Server) getLog(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	text, err := s.Results.Log(ctx, app.Namespace, r.PathValue("result"), r.PathValue("taskRun"))
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Write([]byte(text))
	return nil
}

// explainRun reads the run and its failed TaskRuns' logs, so it needs what getRunLog needs.
func (s *Server) explainRun(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	result := r.PathValue("result")
	run, err := s.Results.Get(ctx, app.Namespace, result)
	if err != nil {
		return err
	}
	ex, err := explain.Run(run, s.Known, s.Version, func(taskRun string) (string, error) {
		return s.Results.Log(ctx, app.Namespace, result, taskRun)
	})
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, ex)
	return nil
}

// listFleetRuns is listRuns across every namespace (or the ?app= one), for Tower's fleet history:
// summary rows only, each with its namespace and app.
func (s *Server) listFleetRuns(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	since, limit := s.window(r)
	if app != nil {
		rows, err := s.Results.List(ctx, app.Namespace, since, app.Created, limit)
		if err != nil {
			return err
		}
		out := make([]results.FleetRow, len(rows))
		for i, row := range rows {
			out[i] = results.FleetRow{Row: row, Namespace: app.Namespace, App: app.Name}
		}
		writeJSON(w, http.StatusOK, map[string]any{"runs": out})
		return nil
	}
	rows, err := s.Results.ListAll(ctx, since, limit)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"runs": rows})
	return nil
}

// listLiveRuns is every PipelineRun and TaskRun in the app's namespace right now: what Tower's CI
// tab polls while runs are in flight.
func (s *Server) listLiveRuns(ctx context.Context, w http.ResponseWriter, _ *http.Request, _ *auth.Caller, app *apps.App) error {
	prs, err := s.Live.PipelineRuns(ctx, app.Namespace)
	if err != nil {
		return err
	}
	trs, err := s.Live.TaskRuns(ctx, app.Namespace)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"pipelineRuns": prs, "taskRuns": trs})
	return nil
}

// getLiveLog streams one step container's log from a running TaskRun's pod. Needs what getRunLog
// needs.
func (s *Server) getLiveLog(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	rc, err := s.Live.Log(ctx, app.Namespace, r.PathValue("taskRun"), r.PathValue("container"))
	if err != nil {
		return err
	}
	defer rc.Close()
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	io.Copy(w, rc) // a stream cut short now has already sent its 200; the client sees a short log
	return nil
}

// fleetNamespace is the ?app= app's namespace, or "" (every namespace) without one.
func fleetNamespace(app *apps.App) string {
	if app == nil {
		return ""
	}
	return app.Namespace
}

// listFleetLiveRuns is every PipelineRun in the cluster (or the ?app= namespace) right now.
func (s *Server) listFleetLiveRuns(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	p, err := readPage(r)
	if err != nil {
		return err
	}
	prs, err := s.Live.PipelineRuns(ctx, fleetNamespace(app))
	if err != nil {
		return err
	}
	page, next := paginate(prs, objKey, p)
	writeList(w, r, map[string]any{"pipelineRuns": page}, next)
	return nil
}

// listFleetLiveTaskRuns is the TaskRuns of the PipelineRuns named in ?pipelineRuns=a,b,c: the fleet
// view reads TaskRuns only for the runs it shows.
func (s *Server) listFleetLiveTaskRuns(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	names, err := live.ParseNames(r.URL.Query().Get("pipelineRuns"))
	if err != nil {
		return err
	}
	trs, err := s.Live.TaskRunsOf(ctx, fleetNamespace(app), names)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"taskRuns": trs})
	return nil
}

func (s *Server) listReleases(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	// ?fromChain=<chain id>: only the releases that came from that build flow (promotion lineage).
	recs, err := s.Releases.ListFrom(ctx, app.Namespace, app.Name, r.URL.Query().Get("fromChain"))
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"releases": recs})
	return nil
}

// listFleetReleases is every release record in the cluster (or the ?app= app's), with its namespace and
// labels: what Tower's Ops Wall polls. Not cached: one label-selected ConfigMap list.
func (s *Server) listFleetReleases(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	p, err := readPage(r)
	if err != nil {
		return err
	}
	name := ""
	if app != nil {
		name = app.Name
	}
	recs, err := s.Releases.ListAll(ctx, fleetNamespace(app), name)
	if err != nil {
		return err
	}
	page, next := paginate(recs, func(r releases.FleetRecord) string { return r.Namespace + "/" + r.Name }, p)
	writeList(w, r, map[string]any{"releases": page}, next)
	return nil
}

// listFleetReleaseEvents is the ReleaseStalled and ReleaseDrift Events about release records in the cluster
// (or the ?app= namespace): Tower's drift view. Not cached.
func (s *Server) listFleetReleaseEvents(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	p, err := readPage(r)
	if err != nil {
		return err
	}
	evs, err := s.Releases.Events(ctx, fleetNamespace(app))
	if err != nil {
		return err
	}
	// An Event has no name in the answer: its key is everything it says.
	key := func(e releases.Event) string {
		return strings.Join([]string{e.Namespace, e.RecordName, e.Reason, e.At, e.Message}, "\x00")
	}
	page, next := paginate(evs, key, p)
	writeList(w, r, map[string]any{"events": page}, next)
	return nil
}

func (s *Server) getRelease(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	rec, err := s.Releases.Get(ctx, app.Namespace, app.Name, r.PathValue("chainId"))
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, rec)
	return nil
}

// getEvidence is Tower's /provenance for one image, read with the app's own registry credential.
func (s *Server) getEvidence(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	image := r.URL.Query().Get("image")
	if image == "" {
		return evidence.Invalid{What: `missing required "image" query param`}
	}
	p, err := s.Evidence.Read(ctx, app.Namespace, image)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, p)
	return nil
}

func (s *Server) listTests(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	q, present := r.URL.Query()["limit"]
	limit := ""
	if present {
		limit = q[0]
	}
	runs, err := s.Tests.Runs(ctx, app.Name, testkube.Limit(limit, present))
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"runs": runs})
	return nil
}

func (s *Server) getTestReport(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	xml, err := s.Tests.Report(ctx, app.Name, r.PathValue("id"))
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "application/xml; charset=utf-8")
	w.Write(xml)
	return nil
}

// HeaderDryRun asks for a dry run like ?dryRun=true does. A caller coming through the API server's service proxy
// (Tower) must use it: the API server refuses a proxied request whose query has dryRun ("dryRun is not supported").
const HeaderDryRun = "X-Glidepath-Dry-Run"

// dryRun reads ?dryRun=true|false and the X-Glidepath-Dry-Run header; either may ask, and they must not disagree.
func dryRun(r *http.Request) (bool, error) {
	parse := func(v string) (bool, bool) {
		switch v {
		case "", "false":
			return false, true
		case "true":
			return true, true
		}
		return false, false
	}
	q, okQ := parse(r.URL.Query().Get("dryRun"))
	h, okH := parse(strings.TrimSpace(r.Header.Get(HeaderDryRun)))
	if !okQ || !okH {
		return false, pipelineruns.Invalid{What: "dryRun must be true or false"}
	}
	if r.URL.Query().Get("dryRun") != "" && r.Header.Get(HeaderDryRun) != "" && q != h {
		return false, pipelineruns.Invalid{What: "dryRun and " + HeaderDryRun + " disagree"}
	}
	return q || h, nil
}

// rerunRun starts a copy of a PipelineRun, once per Idempotency-Key: 201 when this call created it,
// 200 when it is a replay or a dry run.
func (s *Server) rerunRun(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	dry, err := dryRun(r)
	if err != nil {
		return err
	}
	key := r.Header.Get("Idempotency-Key")
	if err := pipelineruns.ValidKey(key); err != nil {
		return err
	}
	name := r.PathValue("name")
	note(w, "idempotencyKeySha256", pipelineruns.KeyHash(app.Name, name, key)[:12])
	out, created, err := s.Runs.Rerun(ctx, app.Namespace, app.Name, name, key, dry)
	if err != nil {
		return err
	}
	note(w, "created", out.Name, "replayed", out.Replayed)
	status := http.StatusOK
	if created {
		status = http.StatusCreated
	}
	writeJSON(w, status, out)
	return nil
}

// cancelRun cancels a PipelineRun (CancelledRunFinally); one already cancelled or finished is a 200
// that says so.
func (s *Server) cancelRun(ctx context.Context, w http.ResponseWriter, r *http.Request, _ *auth.Caller, app *apps.App) error {
	dry, err := dryRun(r)
	if err != nil {
		return err
	}
	out, err := s.Runs.Cancel(ctx, app.Namespace, r.PathValue("name"), dry)
	if err != nil {
		return err
	}
	note(w, "result", out.Status)
	writeJSON(w, http.StatusOK, out)
	return nil
}

// NewLogger writes JSON lines to stdout.
func NewLogger() *slog.Logger { return slog.New(slog.NewJSONHandler(os.Stdout, nil)) }

// listPreviews is the app's preview environments: one per PR labelled preview, as Argo CD has them now. A preview is
// an environment, so reading one needs what listing environments needs.
func (s *Server) listPreviews(ctx context.Context, w http.ResponseWriter, _ *http.Request, _ *auth.Caller, app *apps.App) error {
	ps, err := s.Previews.List(ctx, app.Namespace, app.Name)
	if err != nil {
		return err
	}
	writeJSON(w, http.StatusOK, map[string]any{"previews": ps})
	return nil
}
