package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const host = "results.test"

// leaf makes a self-signed CA:FALSE certificate like the Tekton operator's, valid for dns.
func leaf(t *testing.T, dns string) (tls.Certificate, []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()),
		Subject:      pkix.Name{CommonName: dns},
		DNSNames:     []string{dns},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key},
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
}

type upstreamSrv struct {
	*httptest.Server
	hits  atomic.Int32
	auths atomic.Int32 // requests that carried an Authorization header
}

func startUpstream(t *testing.T, c tls.Certificate) *upstreamSrv {
	t.Helper()
	u := &upstreamSrv{}
	u.Server = httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u.hits.Add(1)
		if r.Header.Get("Authorization") != "" {
			u.auths.Add(1)
		}
		w.Write([]byte("ok:" + r.Header.Get("Authorization")))
	}))
	u.TLS = &tls.Config{Certificates: []tls.Certificate{c}}
	u.StartTLS()
	t.Cleanup(u.Close)
	return u
}

// relay returns a front-end test server for a proxy whose upstream name is host but whose dials go to srv.
func relay(t *testing.T, srv *upstreamSrv, certFile string) *httptest.Server {
	t.Helper()
	dir := t.TempDir()
	tok := filepath.Join(dir, "token")
	os.WriteFile(tok, []byte("secret-token\n"), 0o600)
	addr := srv.Listener.Addr().String()
	vt := &verifiedTransport{file: certFile, dial: func(ctx context.Context, n, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, n, addr)
	}}
	target, _ := url.Parse("https://" + host + ":8080")
	front := httptest.NewServer(newMux(newProxy(target, vt, tok)))
	t.Cleanup(front.Close)
	return front
}

func writeCert(t *testing.T, pemBytes []byte) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "tls.crt")
	if err := os.WriteFile(p, pemBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func get(t *testing.T, base string) (int, string) {
	t.Helper()
	resp, err := http.Get(base + "/apis/x")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b := make([]byte, 256)
	n, _ := resp.Body.Read(b)
	return resp.StatusCode, string(b[:n])
}

// lockedBuffer takes the log output of several goroutines.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

func TestProxiesWithTrustedCertificate(t *testing.T) {
	c, p := leaf(t, host)
	srv := startUpstream(t, c)
	front := relay(t, srv, writeCert(t, p))
	code, body := get(t, front.URL)
	if code != 200 || body != "ok:Bearer secret-token" {
		t.Fatalf("got %d %q", code, body)
	}
}

func TestRefusesOtherCertificateAndSendsNoToken(t *testing.T) {
	_, trusted := leaf(t, host)
	evil, _ := leaf(t, host) // same name, different key
	srv := startUpstream(t, evil)
	front := relay(t, srv, writeCert(t, trusted))
	var logs lockedBuffer
	log.SetOutput(&logs)
	defer log.SetOutput(os.Stderr)
	for i := 0; i < 2; i++ {
		if code, _ := get(t, front.URL); code != http.StatusBadGateway {
			t.Fatalf("want 502, got %d", code)
		}
	}
	if n := strings.Count(logs.String(), "request to Results failed"); n != 1 || !strings.Contains(logs.String(), "x509") {
		t.Fatalf("want the certificate error logged once for two requests, got %d:\n%s", n, logs.String())
	}
	if srv.hits.Load() != 0 || srv.auths.Load() != 0 {
		t.Fatalf("imposter saw %d requests, %d with Authorization", srv.hits.Load(), srv.auths.Load())
	}
}

func TestRefusesWrongHostname(t *testing.T) {
	c, p := leaf(t, "other.test")
	srv := startUpstream(t, c)
	front := relay(t, srv, writeCert(t, p))
	if code, _ := get(t, front.URL); code != http.StatusBadGateway {
		t.Fatalf("want 502, got %d", code)
	}
	if srv.auths.Load() != 0 {
		t.Fatal("token reached a server with the wrong name")
	}
}

func TestBadCertificateFileRefused(t *testing.T) {
	c, _ := leaf(t, host)
	srv := startUpstream(t, c)
	dir := t.TempDir()
	cases := map[string]string{
		"missing":    filepath.Join(dir, "nope"),
		"empty":      writeCert(t, nil),
		"unparsable": writeCert(t, []byte("not a certificate")),
	}
	for name, f := range cases {
		t.Run(name, func(t *testing.T) {
			front := relay(t, srv, f)
			if code, _ := get(t, front.URL); code != http.StatusBadGateway {
				t.Fatalf("want 502, got %d", code)
			}
			if srv.hits.Load() != 0 {
				t.Fatal("request reached upstream")
			}
			resp, err := http.Get(front.URL + "/healthz")
			if err != nil || resp.StatusCode != 200 {
				t.Fatalf("healthz must stay 200: %v", err)
			}
			resp.Body.Close()
		})
	}
}

func TestNoSystemRoots(t *testing.T) {
	// A file with a valid PEM that is not the server's certificate must not fall back to anything else.
	_, other := leaf(t, "unrelated.test")
	c, _ := leaf(t, host)
	srv := startUpstream(t, c)
	front := relay(t, srv, writeCert(t, other))
	if code, _ := get(t, front.URL); code != http.StatusBadGateway {
		t.Fatalf("want 502, got %d", code)
	}
}

func TestRotationWithoutRestart(t *testing.T) {
	c1, p1 := leaf(t, host)
	srv1 := startUpstream(t, c1)
	file := writeCert(t, p1)
	front := relay(t, srv1, file)
	if code, _ := get(t, front.URL); code != 200 {
		t.Fatalf("before rotation: %d", code)
	}
	// The server renews its certificate (new key); the relay still trusts the old one: refused.
	c2, p2 := leaf(t, host)
	srv1.TLS.Certificates = []tls.Certificate{c2}
	srv1.Config.TLSConfig = &tls.Config{Certificates: []tls.Certificate{c2}}
	srv1.CloseClientConnections()
	if code, _ := get(t, front.URL); code != http.StatusBadGateway {
		t.Fatalf("renewed server cert must be refused until the file changes, got %d", code)
	}
	// Idle pooled connection to the old server certificate is still open and valid for this server; once the file
	// is replaced, a new handshake with c2 must be trusted. Replace the file the way kubelet does (rename), with a
	// different size/mtime.
	tmp := file + ".new"
	os.WriteFile(tmp, p2, 0o600)
	future := time.Now().Add(2 * time.Second)
	os.Chtimes(tmp, future, future)
	if err := os.Rename(tmp, file); err != nil {
		t.Fatal(err)
	}
	// Force new connections at the server side by closing client-visible idle connections via the relay reload:
	srv1.CloseClientConnections()
	deadline := time.Now().Add(5 * time.Second)
	for {
		code, _ := get(t, front.URL)
		if code == 200 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("relay did not pick up the renewed certificate, last status %d", code)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func TestRemovedCertificateStopsTrust(t *testing.T) {
	c, p := leaf(t, host)
	srv := startUpstream(t, c)
	file := writeCert(t, p)
	front := relay(t, srv, file)
	if code, _ := get(t, front.URL); code != 200 {
		t.Fatal("setup")
	}
	os.Remove(file)
	hits := srv.hits.Load()
	if code, _ := get(t, front.URL); code != http.StatusBadGateway {
		t.Fatalf("want 502 after the file vanished, got %d", code)
	}
	if srv.hits.Load() != hits {
		t.Fatal("request reached upstream with no trusted certificate")
	}
}
