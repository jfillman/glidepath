// tekton-results-relay re-issues requests to the Tekton Results API with this pod's own ServiceAccount token.
//
// Results does its own TokenReview/SubjectAccessReview and needs to see a bearer token, but the API server's
// services/proxy subresource does not forward the caller's Authorization header. The relay sits where Results would
// and calls it as itself; the ClusterRole in this chart's template (results.tekton.dev get/list) decides what it can
// read. Its caller is glidepath-api (RESULTS_URL), which authorizes each person before it asks
// (docs/admin/tekton-results.md).
//
// Plain HTTP on the incoming side; Results' own certificate is self-signed, so the upstream TLS is not verified.
package main

import (
	"crypto/tls"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
)

const (
	// Matches the projected volume's mountPath+path in this chart's own Deployment
	// template (charts/glidepath-control-plane/templates/tekton/tekton-results-relay.yaml).
	tokenPath = "/var/run/secrets/results/token"
	upstream  = "https://tekton-results-api-service.tekton-pipelines.svc.cluster.local:8080"
)

func main() {
	target, err := url.Parse(upstream)
	if err != nil {
		log.Fatalf("tekton-results-relay: parsing upstream url: %v", err)
	}

	proxy := httputil.NewSingleHostReverseProxy(target)
	// Results' own cert is self-signed (tektoncd/operator generates it); see
	// docs/admin/tekton-results.md's "--insecure" note for the tkn CLI equivalent.
	proxy.Transport = &http.Transport{
		TLSClientConfig: &tls.Config{InsecureSkipVerify: true},
	}
	baseDirector := proxy.Director
	proxy.Director = func(req *http.Request) {
		baseDirector(req)
		token, err := os.ReadFile(tokenPath)
		if err != nil {
			// Results rejects the unauthenticated request itself (401 "unable to find token"),
			// which the caller sees; the relay keeps serving.
			log.Printf("tekton-results-relay: reading own token: %v", err)
			return
		}
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.Handle("/", proxy)

	log.Println("tekton-results-relay: listening on :8080")
	log.Fatal(http.ListenAndServe(":8080", mux))
}
