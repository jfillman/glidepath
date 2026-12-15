package main

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/glidepath/broker/token-review-interceptor/internal/githubapp"

	authenticationv1 "k8s.io/api/authentication/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/client-go/kubernetes/fake"
	k8stesting "k8s.io/client-go/testing"
)

const gateSA = "system:serviceaccount:app-boarding-api-cicd:gate-orchestrator"

func listerOf(objs ...*unstructured.Unstructured) repoLister {
	return func(ns string) ([]unstructured.Unstructured, error) {
		var out []unstructured.Unstructured
		for _, o := range objs {
			if o.GetNamespace() == ns {
				out = append(out, *o)
			}
		}
		return out, nil
	}
}

func TestGateChecksScope(t *testing.T) {
	const ns = "app-boarding-api-cicd"
	app := repoCR(ns, "boarding-api", "https://github.com/jfillman/boarding-api")
	gitops := repoCR(ns, "gitops-boarding-api", "https://github.com/jfillman/gitops-boarding-api.git")
	shared := repoCR(ns, "gitops-cluster-dev", "https://github.com/jfillman/gitops-cluster-dev")
	other := []*unstructured.Unstructured{
		repoCR("app-gate-api-cicd", "gate-api", "https://github.com/jfillman/gate-api"),
		repoCR("app-gate-api-cicd", "gitops-gate-api", "https://github.com/jfillman/gitops-gate-api"),
	}
	std := listerOf(append([]*unstructured.Unstructured{app, gitops, shared}, other...)...)
	want := map[string]string{"checks": "write", "pull_requests": "read"}
	cases := []struct {
		name   string
		caller string
		list   repoLister
		req    promoterTokenRequest
		code   int
		owner  string
		repo   string
	}{
		{"the run's own gitops repo", gateSA, std, promoterTokenRequest{Purpose: "gate-checks"}, 200, "jfillman", "gitops-boarding-api"},
		{"the same repo named in the request", gateSA, std, promoterTokenRequest{Purpose: "gate-checks", Owner: "JFillman", Repo: "gitops-boarding-api"}, 200, "jfillman", "gitops-boarding-api"},
		{"another namespace's orchestrator gets its own repo", "system:serviceaccount:app-gate-api-cicd:gate-orchestrator", std, promoterTokenRequest{Purpose: "gate-checks"}, 200, "jfillman", "gitops-gate-api"},
		{"another app's gitops repo in the request", gateSA, std, promoterTokenRequest{Purpose: "gate-checks", Owner: "jfillman", Repo: "gitops-gate-api"}, 403, "", ""},
		{"the shared gitops repo in the request", gateSA, std, promoterTokenRequest{Purpose: "gate-checks", Owner: "jfillman", Repo: "gitops-cluster-dev"}, 403, "", ""},
		{"the app repo in the request", gateSA, std, promoterTokenRequest{Purpose: "gate-checks", Owner: "jfillman", Repo: "boarding-api"}, 403, "", ""},
		{"another owner in the request", gateSA, std, promoterTokenRequest{Purpose: "gate-checks", Owner: "someone-else", Repo: "gitops-boarding-api"}, 403, "", ""},
		{"the pipeline runner of the same namespace", "system:serviceaccount:app-boarding-api-cicd:pipeline-runner", std, promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"pipeline-trigger of the same namespace", "system:serviceaccount:app-boarding-api-cicd:pipeline-trigger", std, promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"the promoter", "system:serviceaccount:platform-catalog:glidepath-promoter", std, promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"glidepath-api", apiSA, std, promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"a user, not a ServiceAccount", "gate-orchestrator", std, promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"a name that only ends in gate-orchestrator", "system:serviceaccount:app-boarding-api-cicd:x-gate-orchestrator", std, promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"a gate-orchestrator outside an app CI namespace", "system:serviceaccount:tenant-x:gate-orchestrator",
			listerOf(repoCR("tenant-x", "boarding-api", "https://github.com/jfillman/boarding-api"), repoCR("tenant-x", "gitops-boarding-api", "https://github.com/jfillman/gitops-boarding-api")),
			promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"a namespace that only ends in -cicd", "system:serviceaccount:team-boarding-api-cicd:gate-orchestrator",
			listerOf(repoCR("team-boarding-api-cicd", "boarding-api", "https://github.com/jfillman/boarding-api"), repoCR("team-boarding-api-cicd", "gitops-boarding-api", "https://github.com/jfillman/gitops-boarding-api")),
			promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"an infra CI namespace is accepted", "system:serviceaccount:infra-broker-cicd:gate-orchestrator",
			listerOf(repoCR("infra-broker-cicd", "broker", "https://github.com/jfillman/broker"), repoCR("infra-broker-cicd", "gitops-broker", "https://github.com/jfillman/gitops-broker")),
			promoterTokenRequest{Purpose: "gate-checks"}, 200, "jfillman", "gitops-broker"},
		{"a namespace with no app gitops repo", "system:serviceaccount:app-ghost-cicd:gate-orchestrator", std, promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"only a shared gitops repo", gateSA, listerOf(app, shared), promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"a gitops CR with no app CR beside it", gateSA, listerOf(gitops), promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"two app gitops repos", gateSA, listerOf(app, gitops, repoCR(ns, "second", "https://github.com/jfillman/second"), repoCR(ns, "gitops-second", "https://github.com/jfillman/gitops-second")), promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"a CR URL naming another repo", gateSA, listerOf(app, repoCR(ns, "gitops-boarding-api", "https://github.com/jfillman/gitops-gate-api")), promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"a CR URL off GitHub", gateSA, listerOf(app, repoCR(ns, "gitops-boarding-api", "https://example.com/jfillman/gitops-boarding-api")), promoterTokenRequest{Purpose: "gate-checks"}, 403, "", ""},
		{"the list fails", gateSA, func(string) ([]unstructured.Unstructured, error) { return nil, errors.New("boom") }, promoterTokenRequest{Purpose: "gate-checks"}, 502, "", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			scope, code, err := gateChecksScope(c.caller, c.list, c.req)
			if code != c.code {
				t.Fatalf("code %d, want %d (err %v)", code, c.code, err)
			}
			if c.code != http.StatusOK {
				if err == nil {
					t.Fatal("no error for a refusal")
				}
				return
			}
			if scope.UsePromoterApp || scope.Owner != c.owner || scope.Repo != c.repo {
				t.Fatalf("scope %+v, want the platform App on %s/%s", scope, c.owner, c.repo)
			}
			if len(scope.Permissions) != len(want) || scope.Permissions["checks"] != "write" || scope.Permissions["pull_requests"] != "read" {
				t.Fatalf("permissions %v, want exactly %v", scope.Permissions, want)
			}
		})
	}
	// The promoter's own path never serves the purpose, configured or not.
	full := promoterConfig{Caller: gateSA, DispatchRepo: "o/r", App: &githubapp.Creds{}}
	if _, code, err := scopeFor(full, gateSA, promoterTokenRequest{Purpose: "gate-checks", Owner: "jfillman", Repo: "gitops-boarding-api"}); code != http.StatusForbidden {
		t.Fatalf("scopeFor served gate-checks: %d %v", code, err)
	}
}

// The whole endpoint against a GitHub stub: the platform App mints, the token request GitHub sees names only the
// run's gitops repo with checks write and pull requests read, it works with the promoter off, and a refused caller
// mints nothing.
func TestGateChecksTokenEndpoint(t *testing.T) {
	var mints []map[string]any
	gh := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/repos/jfillman/gitops-boarding-api/installation":
			io.WriteString(w, `{"id": 42}`)
		case r.Method == http.MethodPost && r.URL.Path == "/app/installations/42/access_tokens":
			var body map[string]any
			json.NewDecoder(r.Body).Decode(&body)
			mints = append(mints, body)
			w.WriteHeader(http.StatusCreated)
			io.WriteString(w, `{"token": "ghs_checks", "expires_at": "2026-12-15T13:00:00Z"}`)
		default:
			t.Errorf("unexpected GitHub call %s %s", r.Method, r.URL)
			http.NotFound(w, r)
		}
	}))
	defer gh.Close()
	defer githubapp.SetAPIBaseForTest(gh.URL)()

	cs := fake.NewSimpleClientset()
	cs.PrependReactor("create", "tokenreviews", func(a k8stesting.Action) (bool, runtime.Object, error) {
		tr := a.(k8stesting.CreateAction).GetObject().(*authenticationv1.TokenReview)
		if len(tr.Spec.Audiences) != 1 || tr.Spec.Audiences[0] != promoterAudience {
			return true, &authenticationv1.TokenReview{Status: authenticationv1.TokenReviewStatus{Error: "wrong audience"}}, nil
		}
		if !strings.HasPrefix(tr.Spec.Token, "t-") {
			return true, &authenticationv1.TokenReview{Status: authenticationv1.TokenReviewStatus{Error: "bad token"}}, nil
		}
		return true, &authenticationv1.TokenReview{Status: authenticationv1.TokenReviewStatus{
			Authenticated: true, User: authenticationv1.UserInfo{Username: strings.TrimPrefix(tr.Spec.Token, "t-")}}}, nil
	})
	dyn := repos(
		repoCR("app-boarding-api-cicd", "boarding-api", "https://github.com/jfillman/boarding-api"),
		repoCR("app-boarding-api-cicd", "gitops-boarding-api", "https://github.com/jfillman/gitops-boarding-api"),
	)
	// The promoter is off (no PROMOTER_CALLER): gate-checks does not depend on it.
	h := handlePromoterToken(cs, dyn, testCreds(t), promoterConfig{})

	call := func(token, body string) (int, githubInstallationTokenResponse) {
		req := httptest.NewRequest(http.MethodPost, "/promoter-token", strings.NewReader(body))
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		rec := httptest.NewRecorder()
		h(rec, req)
		var out githubInstallationTokenResponse
		json.Unmarshal(rec.Body.Bytes(), &out)
		return rec.Code, out
	}
	if code, out := call("t-"+gateSA, `{"purpose":"gate-checks"}`); code != 200 || out.Token != "ghs_checks" || out.ExpiresAt == "" {
		t.Fatalf("gate-orchestrator: %d %+v", code, out)
	}
	if len(mints) != 1 {
		t.Fatalf("mints: %v", mints)
	}
	raw, _ := json.Marshal(mints[0])
	if string(raw) != `{"permissions":{"checks":"write","pull_requests":"read"},"repositories":["gitops-boarding-api"]}` {
		t.Fatalf("the mint request is not down-scoped: %s", raw)
	}
	for _, c := range []struct {
		token, body string
		code        int
	}{
		{"", `{"purpose":"gate-checks"}`, 401},
		{"bad", `{"purpose":"gate-checks"}`, 401},
		{"t-system:serviceaccount:app-boarding-api-cicd:pipeline-runner", `{"purpose":"gate-checks"}`, 403},
		{"t-system:serviceaccount:app-boarding-api-cicd:pipeline-trigger", `{"purpose":"gate-checks"}`, 403},
		{"t-system:serviceaccount:platform-catalog:glidepath-promoter", `{"purpose":"gate-checks"}`, 403},
		{"t-system:serviceaccount:app-gate-api-cicd:gate-orchestrator", `{"purpose":"gate-checks"}`, 403}, // no CRs there
		{"t-" + gateSA, `{"purpose":"gate-checks","owner":"jfillman","repo":"gitops-gate-api"}`, 403},
		// The orchestrator gets nothing else from this endpoint: the promoter's purposes refuse it.
		{"t-" + gateSA, `{"purpose":"release-pr","owner":"jfillman","repo":"gitops-boarding-api"}`, 503},
		{"t-" + gateSA, `not json`, 400},
	} {
		if code, out := call(c.token, c.body); code != c.code || out.Token != "" {
			t.Errorf("%s %s: %d %+v, want %d", c.token, c.body, code, out, c.code)
		}
	}
	if len(mints) != 1 {
		t.Fatalf("a refused request minted: %v", mints)
	}
}
