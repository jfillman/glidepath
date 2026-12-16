// tekton-results-relay re-issues requests to the Tekton Results API with this pod's own ServiceAccount token.
//
// Results does its own TokenReview/SubjectAccessReview and needs to see a bearer token, but the API server's
// services/proxy subresource does not forward the caller's Authorization header. The relay sits where Results would
// and calls it as itself; the ClusterRole in this chart's template (results.tekton.dev get/list) decides what it can
// read. Its caller is glidepath-api (RESULTS_URL), which authorizes each person before it asks
// (docs/admin/tekton-results.md).
//
// Plain HTTP on the incoming side. The upstream side is verified: Results serves a certificate the Tekton operator
// self-signs, and the relay trusts exactly that one file (certPath, the tls.crt key of the operator's
// tekton-results-tls Secret, mounted without the private key) and no system roots. It is read again whenever it
// changes, so a renewed certificate needs no restart. If the file is missing, empty or unparsable the request is
// answered 502 and the token is never put on the wire.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"
)

const (
	// Match the volumes' mountPath+path in this chart's own Deployment template
	// (charts/glidepath-control-plane/templates/tekton/tekton-results-relay.yaml).
	tokenPath = "/var/run/secrets/results/token"
	certPath  = "/etc/tekton-results-ca/tls.crt"
	upstream  = "https://tekton-results-api-service.tekton-pipelines.svc.cluster.local:8080"
)

// verifiedTransport is an http.RoundTripper that trusts only the certificate in file. The file is checked on every
// request (a stat); when its size or modification time changed it is parsed again, and a new Transport replaces
// the old one, whose idle connections are closed.
type verifiedTransport struct {
	file string
	dial func(ctx context.Context, network, addr string) (net.Conn, error) // nil = default; tests only

	mu      sync.Mutex
	size    int64
	modTime time.Time
	loaded  bool
	rt      *http.Transport
	lastErr string // the reason last logged, so a persistent fault is logged once, not per request

	upstreamErr string // the same for a request Results itself failed, a certificate that does not verify included
}

func (v *verifiedTransport) current() (*http.Transport, error) {
	v.mu.Lock()
	defer v.mu.Unlock()
	st, err := os.Stat(v.file)
	if err != nil {
		return nil, v.fail(fmt.Errorf("results certificate: %w", err))
	}
	if v.loaded && v.rt != nil && st.Size() == v.size && st.ModTime().Equal(v.modTime) {
		return v.rt, nil
	}
	pemBytes, err := os.ReadFile(v.file)
	if err != nil {
		return nil, v.fail(fmt.Errorf("results certificate: %w", err))
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pemBytes) {
		return nil, v.fail(errors.New("results certificate: file holds no PEM certificate"))
	}
	if v.rt != nil {
		v.rt.CloseIdleConnections()
	}
	v.rt = &http.Transport{
		TLSClientConfig:     &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12},
		DialContext:         v.dial,
		TLSHandshakeTimeout: 10 * time.Second,
		IdleConnTimeout:     90 * time.Second,
	}
	v.size, v.modTime, v.loaded = st.Size(), st.ModTime(), true
	if v.lastErr != "" {
		log.Printf("tekton-results-relay: results certificate loaded from %s, verification is back", v.file)
		v.lastErr = ""
	} else {
		log.Printf("tekton-results-relay: results certificate loaded from %s", v.file)
	}
	return v.rt, nil
}

// fail forgets the loaded certificate (a bad file must not keep a stale one trusted) and logs a new reason once.
func (v *verifiedTransport) fail(err error) error {
	if v.rt != nil {
		v.rt.CloseIdleConnections()
		v.rt = nil
	}
	v.loaded = false
	if msg := err.Error(); msg != v.lastErr {
		v.lastErr = msg
		log.Printf("tekton-results-relay: refusing requests to Results: %v", err)
	}
	return err
}

func (v *verifiedTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	rt, err := v.current()
	if err != nil {
		return nil, err
	}
	resp, err := rt.RoundTrip(req)
	v.report(err)
	return resp, err
}

// report logs a failed connection to Results once per reason, and once more when it works again. A caller that went
// away is not a fault.
func (v *verifiedTransport) report(err error) {
	if errors.Is(err, context.Canceled) {
		return
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	msg := ""
	if err != nil {
		msg = err.Error()
	}
	if msg == v.upstreamErr {
		return
	}
	v.upstreamErr = msg
	if err != nil {
		log.Printf("tekton-results-relay: request to Results failed: %v", err)
	} else {
		log.Print("tekton-results-relay: requests to Results work again")
	}
}

// newProxy builds the reverse proxy to target. The Authorization header is set in the Director, which runs before
// the transport; a transport that refuses (no trusted certificate, certificate mismatch) means the request never
// reaches the network with it.
func newProxy(target *url.URL, rt http.RoundTripper, tokenFile string) *httputil.ReverseProxy {
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.Transport = rt
	baseDirector := proxy.Director
	proxy.Director = func(req *http.Request) {
		baseDirector(req)
		token, err := os.ReadFile(tokenFile)
		if err != nil {
			// Results rejects the unauthenticated request itself (401 "unable to find token"),
			// which the caller sees; the relay keeps serving.
			log.Printf("tekton-results-relay: reading own token: %v", err)
			req.Header.Del("Authorization")
			return
		}
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	}
	proxy.ErrorHandler = func(w http.ResponseWriter, r *http.Request, err error) {
		// The transport has logged the reason; the caller gets 502.
		http.Error(w, "tekton-results-relay: cannot reach Results with a verified connection", http.StatusBadGateway)
	}
	return proxy
}

func newMux(proxy http.Handler) *http.ServeMux {
	mux := http.NewServeMux()
	// Liveness only: a missing certificate is a configuration fault a restart does not fix, so it is not a
	// reason to kill the pod. Requests are refused with 502 until the file is good.
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.Handle("/", proxy)
	return mux
}

func main() {
	target, err := url.Parse(upstream)
	if err != nil {
		log.Fatalf("tekton-results-relay: parsing upstream url: %v", err)
	}
	proxy := newProxy(target, &verifiedTransport{file: certPath}, tokenPath)
	log.Println("tekton-results-relay: listening on :8080")
	log.Fatal(http.ListenAndServe(":8080", newMux(proxy)))
}
