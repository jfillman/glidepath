package auth

import (
	"bytes"
	"encoding/pem"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func tlsKeys(t *testing.T) (*httptest.Server, string) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("{}")) }))
	t.Cleanup(srv.Close)
	f := filepath.Join(t.TempDir(), "ca.crt")
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})
	if err := os.WriteFile(f, pemBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	return srv, f
}

func TestJWKSClientTrustsTheNamedCA(t *testing.T) {
	srv, ca := tlsKeys(t)
	c, err := JWKSClient(ca, &http.Client{Timeout: 5 * time.Second})
	if err != nil {
		t.Fatal(err)
	}
	resp, err := c.Get(srv.URL)
	if err != nil {
		t.Fatalf("fetch with the CA: %v", err)
	}
	resp.Body.Close()
}

func TestJWKSClientWithoutCAFailsVerification(t *testing.T) {
	srv, _ := tlsKeys(t)
	c, err := JWKSClient("", &http.Client{Timeout: 5 * time.Second})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Get(srv.URL); err == nil {
		t.Fatal("fetch from a server signed by an unknown CA succeeded")
	}
}

func TestJWKSClientBadFile(t *testing.T) {
	dir := t.TempDir()
	empty := filepath.Join(dir, "empty.crt")
	os.WriteFile(empty, []byte("not a cert"), 0o600)
	for name, f := range map[string]string{"missing": filepath.Join(dir, "none.crt"), "no certificate": empty} {
		if _, err := JWKSClient(f, &http.Client{}); err == nil {
			t.Errorf("%s: want a start error", name)
		}
	}
}

func TestWarnPlainJWKS(t *testing.T) {
	var buf bytes.Buffer
	log := slog.New(slog.NewTextHandler(&buf, nil))
	WarnPlainJWKS(log, "https://people-dex.autopilot-system.svc:5557/dex/keys")
	if buf.Len() != 0 {
		t.Fatalf("https warned: %s", buf.String())
	}
	WarnPlainJWKS(log, "http://people-dex.autopilot-system.svc:5556/dex/keys")
	if !strings.Contains(buf.String(), "plain http") {
		t.Fatalf("plain http did not warn: %q", buf.String())
	}
}
