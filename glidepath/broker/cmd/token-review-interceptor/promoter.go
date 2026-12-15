package main

// /promoter-token (ADR-0029 phase 2): the GitHub tokens Glidepath's promote pipeline needs, for that pipeline's
// ServiceAccount only, plus one for the gate orchestrator. Three purposes, each a single-repo token with the fewest
// permissions that do the job:
//
//   - dispatch: the Flight promoter App (a second App, owned by the Flight registry's account) on its one
//     workflow repo, actions: write. Starting that workflow is the only way anything writes Flight: GHCR refuses App
//     tokens, so the workflow's own GITHUB_TOKEN does the copy (phase 0).
//   - release-pr: the platform App on a gitops-<app> repo, to read the release PR and post its image-promotion
//     check run and PR comment. The caller's namespace owns no Repository CR, so /github-installation-token's ownership rule
//     cannot apply; this endpoint trusts exactly one ServiceAccount instead, configured, never a namespace.
//
//   - gate-checks (gate orchestration GO-2): the platform App on the gitops-<app> repo of the calling run, checks: write
//     and pull_requests: read, for the gate-orchestrator Pipeline that posts and patches every gate's check run. Unlike
//     the two above it is not for the promoter: only a ServiceAccount named gate-orchestrator may ask, in the app's own
//     -cicd namespace, and the repo comes from that namespace's PaC Repository CRs, never from the request
//     (gateChecksScope).
//
// The promoter App's key is mounted here, next to the platform App's, so no Task pod ever holds either key.

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"regexp"
	"strings"
	"sync"

	"github.com/glidepath/broker/token-review-interceptor/internal/githubapp"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/client-go/dynamic"
	"k8s.io/client-go/kubernetes"
)

const promoterAudience = "glidepath-promoter"

// promoterCredsDir is a var only so the late-load test can point it at a temp dir.
var promoterCredsDir = "/etc/flight-promoter-app"

type promoterConfig struct {
	// Caller is the one ServiceAccount allowed, as TokenReview names it: system:serviceaccount:<ns>:<name>.
	Caller string
	// DispatchRepo is <owner>/<repo> of the promoter workflow.
	DispatchRepo string
	// App holds the promoter App's credentials; nil when not mounted (dispatch then answers 503).
	App *githubapp.Creds
}

type promoterTokenRequest struct {
	Purpose string `json:"purpose"`
	Owner   string `json:"owner"`
	Repo    string `json:"repo"`
}

type promoterScope struct {
	UsePromoterApp bool
	Owner, Repo    string
	Permissions    map[string]string
}

var (
	gitopsRepoPattern = regexp.MustCompile(`^gitops-[a-z0-9][a-z0-9-]*$`)
	ownerPattern      = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9-]*$`)
)

// scopeFor is the whole authorization decision, pure so it is tested as a table.
func scopeFor(cfg promoterConfig, caller string, req promoterTokenRequest) (promoterScope, int, error) {
	if cfg.Caller == "" {
		return promoterScope{}, http.StatusServiceUnavailable, fmt.Errorf("promoter tokens are not configured (PROMOTER_CALLER unset)")
	}
	if caller != cfg.Caller {
		return promoterScope{}, http.StatusForbidden, fmt.Errorf("%s is not the promoter", caller)
	}
	switch req.Purpose {
	case "dispatch":
		owner, repo, ok := strings.Cut(cfg.DispatchRepo, "/")
		if !ok || owner == "" || repo == "" {
			return promoterScope{}, http.StatusServiceUnavailable, fmt.Errorf("PROMOTER_DISPATCH_REPO %q is not <owner>/<repo>", cfg.DispatchRepo)
		}
		if cfg.App == nil {
			return promoterScope{}, http.StatusServiceUnavailable, fmt.Errorf("the promoter App's credentials are not mounted at %s", promoterCredsDir)
		}
		return promoterScope{UsePromoterApp: true, Owner: owner, Repo: repo,
			Permissions: map[string]string{"actions": "write"}}, http.StatusOK, nil
	case "release-pr":
		if !ownerPattern.MatchString(req.Owner) || !gitopsRepoPattern.MatchString(req.Repo) {
			return promoterScope{}, http.StatusForbidden, fmt.Errorf("release-pr tokens are for gitops-<app> repos only, not %s/%s", req.Owner, req.Repo)
		}
		return promoterScope{Owner: req.Owner, Repo: req.Repo,
			Permissions: map[string]string{"checks": "write", "contents": "read", "pull_requests": "write"}}, http.StatusOK, nil
	case purposeGateChecks:
		// Never reached through the handler, which sends gate-checks to gateChecksScope: the promoter is not its caller.
		return promoterScope{}, http.StatusForbidden, fmt.Errorf("gate-checks tokens are for the %s ServiceAccount only", gateOrchestratorSA)
	default:
		return promoterScope{}, http.StatusBadRequest, fmt.Errorf("purpose must be dispatch, release-pr or gate-checks, not %q", req.Purpose)
	}
}

const (
	purposeGateChecks = "gate-checks"
	// gateOrchestratorSA is the ServiceAccount the gate-orchestrator Pipeline runs as, in each app's -cicd namespace.
	gateOrchestratorSA = "gate-orchestrator"
)

// appCINamespacePattern is an app's or InfraService's -cicd namespace, the chart's own app-namespace pattern
// (glidepath-control-plane values, runParams) and the one the admission policies match. A gate-orchestrator
// ServiceAccount anywhere else is refused: a tenant who can make a ServiceAccount and two Repository CRs in some other
// namespace must not get a checks: write token.
var appCINamespacePattern = regexp.MustCompile(`^(app|infra)-[a-z0-9-]{1,62}-cicd$`)

// gateChecksPermissions is the whole permission set of a gate-checks token: post and patch check runs, read the PR.
func gateChecksPermissions() map[string]string {
	return map[string]string{"checks": "write", "pull_requests": "read"}
}

// repoLister lists the PaC Repository CRs in one namespace.
type repoLister func(namespace string) ([]unstructured.Unstructured, error)

// gateChecksScope is the whole gate-checks decision, pure but for the lister so it is tested as a table.
//
//   - The caller is a ServiceAccount named gate-orchestrator (TokenReview's system:serviceaccount:<ns>:gate-orchestrator)
//     in an app's CI namespace (appCINamespacePattern). Any other ServiceAccount, the promoter's included, and a
//     gate-orchestrator in any other namespace are refused.
//   - The repo is the app's own gitops repo in the caller's namespace: the one Repository CR named gitops-<name> beside a
//     Repository CR named <name> (the pair glidepath-app renders for an app with a gitops repo). An extraGitopsRepos CR
//     (a shared gitops-cluster-* repo, no app CR beside it) is not the run's repo and is never chosen. None, or more
//     than one, is refused.
//   - Owner and repo come from that CR's spec.url. The request's owner and repo are optional; if given, they must name
//     the same repo, so a caller that asks for another repo is refused, never silently handed this one.
func gateChecksScope(caller string, list repoLister, req promoterTokenRequest) (promoterScope, int, error) {
	parts := strings.Split(caller, ":")
	if len(parts) != 4 || parts[0] != "system" || parts[1] != "serviceaccount" || parts[2] == "" || parts[3] != gateOrchestratorSA {
		return promoterScope{}, http.StatusForbidden, fmt.Errorf("%s may not ask for gate-checks tokens (only a %s ServiceAccount may)", caller, gateOrchestratorSA)
	}
	namespace := parts[2]
	if !appCINamespacePattern.MatchString(namespace) {
		return promoterScope{}, http.StatusForbidden, fmt.Errorf("%s is not in an app's CI namespace (%s)", caller, appCINamespacePattern)
	}
	items, err := list(namespace)
	if err != nil {
		return promoterScope{}, http.StatusBadGateway, fmt.Errorf("listing Repository CRs in %s: %w", namespace, err)
	}
	urls := map[string]string{}
	for _, item := range items {
		url, _, _ := unstructured.NestedString(item.Object, "spec", "url")
		urls[item.GetName()] = url
	}
	var found []string
	for name := range urls {
		if app, ok := strings.CutPrefix(name, "gitops-"); ok && gitopsRepoPattern.MatchString(name) {
			if _, hasApp := urls[app]; hasApp {
				found = append(found, name)
			}
		}
	}
	if len(found) != 1 {
		return promoterScope{}, http.StatusForbidden, fmt.Errorf("namespace %s must have exactly one app gitops Repository CR (gitops-<app> beside <app>), found %d", namespace, len(found))
	}
	m := githubRepoRE.FindStringSubmatch(urls[found[0]])
	if m == nil || !ownerPattern.MatchString(m[1]) || !strings.EqualFold(m[2], found[0]) {
		return promoterScope{}, http.StatusForbidden, fmt.Errorf("Repository CR %s/%s has no GitHub URL for that repo", namespace, found[0])
	}
	owner, repo := m[1], m[2]
	if (req.Owner != "" && !strings.EqualFold(req.Owner, owner)) || (req.Repo != "" && !strings.EqualFold(req.Repo, repo)) {
		return promoterScope{}, http.StatusForbidden, fmt.Errorf("gate-checks tokens are only for this run's own gitops repo, %s/%s, not %s/%s", owner, repo, req.Owner, req.Repo)
	}
	return promoterScope{Owner: owner, Repo: repo, Permissions: gateChecksPermissions()}, http.StatusOK, nil
}

// namespaceRepos lists the Repository CRs in one namespace, read-only (the broker's existing list RBAC).
func namespaceRepos(dynClient dynamic.Interface) repoLister {
	return func(namespace string) ([]unstructured.Unstructured, error) {
		list, err := dynClient.Resource(repositoryGVR).Namespace(namespace).List(context.Background(), metav1.ListOptions{})
		if err != nil {
			return nil, err
		}
		return list.Items, nil
	}
}

// loadPromoter reads the configuration at startup. A missing key mount is not fatal: the broker's other endpoints keep
// working, dispatch answers 503 with the reason, and every request retries the load (withApp), because the mount is
// optional and its Secret usually syncs after the pods start (first seen 2026-10-27).
func loadPromoter() promoterConfig {
	cfg := promoterConfig{Caller: os.Getenv("PROMOTER_CALLER"), DispatchRepo: os.Getenv("PROMOTER_DISPATCH_REPO")}
	if cfg.Caller == "" {
		return cfg
	}
	creds, err := githubapp.LoadCredsFrom(promoterCredsDir)
	if err != nil {
		log.Printf("promoter App credentials not loaded (dispatch will answer 503): %v", err)
		return cfg
	}
	cfg.App = creds
	return cfg
}

// withApp returns cfg with the promoter App's credentials, loading them now if startup could not: the kubelet fills an
// optional Secret volume once the Secret exists, without a restart.
func (l *promoterLoader) withApp() promoterConfig {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.cfg.Caller != "" && l.cfg.App == nil {
		if creds, err := githubapp.LoadCredsFrom(promoterCredsDir); err == nil {
			l.cfg.App = creds
			log.Printf("promoter App credentials loaded from %s", promoterCredsDir)
		}
	}
	return l.cfg
}

type promoterLoader struct {
	mu  sync.Mutex
	cfg promoterConfig
}

func handlePromoterToken(clientset kubernetes.Interface, dynClient dynamic.Interface, platformApp *githubapp.Creds, startup promoterConfig) http.HandlerFunc {
	loader := &promoterLoader{cfg: startup}
	return func(w http.ResponseWriter, r *http.Request) {
		cfg := loader.withApp()
		w.Header().Set("Content-Type", "application/json")
		fail := func(code int, msg string) {
			log.Printf("promoter failed: status=%d reason=%q", code, msg)
			w.WriteHeader(code)
			_ = json.NewEncoder(w).Encode(githubInstallationTokenResponse{Error: msg})
		}

		token := bearerToken(r.Header.Get("Authorization"))
		if token == "" {
			fail(http.StatusUnauthorized, "missing or malformed Authorization: Bearer <token> header")
			return
		}
		caller, authErr := verifyCallerUsername(clientset, token, promoterAudience)
		if authErr != "" {
			fail(http.StatusUnauthorized, authErr)
			return
		}
		var req promoterTokenRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			fail(http.StatusBadRequest, "request body must be {\"purpose\":..., \"owner\":..., \"repo\":...}")
			return
		}
		var scope promoterScope
		var code int
		var err error
		if req.Purpose == purposeGateChecks {
			// Served whether or not the promoter is configured: it is the platform App's, for another caller.
			scope, code, err = gateChecksScope(caller, namespaceRepos(dynClient), req)
		} else {
			scope, code, err = scopeFor(cfg, caller, req)
		}
		if err != nil {
			fail(code, err.Error())
			return
		}

		app := platformApp
		if scope.UsePromoterApp {
			app = cfg.App
		}
		appJWT, err := app.SignAppJWT()
		if err != nil {
			fail(http.StatusInternalServerError, "signing App JWT: "+err.Error())
			return
		}
		installationID, err := githubapp.InstallationIDForRepo(appJWT, scope.Owner, scope.Repo)
		if err != nil {
			fail(http.StatusBadGateway, err.Error())
			return
		}
		instToken, expiresAt, err := githubapp.MintScopedToken(appJWT, installationID, scope.Repo, scope.Permissions)
		if err != nil {
			fail(http.StatusBadGateway, err.Error())
			return
		}
		log.Printf("promoter token: %s for %s on %s/%s (%v)", req.Purpose, caller, scope.Owner, scope.Repo, scope.Permissions)
		_ = json.NewEncoder(w).Encode(githubInstallationTokenResponse{Token: instToken, ExpiresAt: expiresAt})
	}
}
