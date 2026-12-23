package auth

import (
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"strings"
)

// JWKSClient returns the http.Client that reads the OIDC issuer's keys. With caFile empty it is base unchanged
// (system roots only). With caFile set, that PEM is added to a copy of the system pool for this client alone, so a
// cluster-CA-signed https key URL verifies without trusting the CA for anything else glidepath-api calls. An
// unreadable file, or one with no certificate in it, is an error: the caller refuses to start rather than fall back.
func JWKSClient(caFile string, base *http.Client) (*http.Client, error) {
	if caFile == "" {
		return base, nil
	}
	pem, err := os.ReadFile(caFile)
	if err != nil {
		return nil, fmt.Errorf("OIDC_JWKS_CA_FILE: %w", err)
	}
	pool, err := x509.SystemCertPool()
	if err != nil || pool == nil {
		pool = x509.NewCertPool()
	}
	if !pool.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("OIDC_JWKS_CA_FILE %s holds no PEM certificate", caFile)
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: pool}
	c := *base
	c.Transport = tr
	return &c, nil
}

// WarnPlainJWKS logs a warning when the key URL is plain http: the signing keys then cross the cluster network
// unauthenticated. It does not refuse (the chart's api.oidc.jwksUrl moves to https first).
func WarnPlainJWKS(log *slog.Logger, jwksURL string) {
	if u, err := url.Parse(jwksURL); err == nil && strings.EqualFold(u.Scheme, "http") {
		log.Warn("OIDC_JWKS_URL is plain http: the issuer's signing keys are fetched without TLS. Set it to the https key URL and OIDC_JWKS_CA_FILE to the CA that signs it (the chart's api.oidc.jwksCAConfigMap)", "url", jwksURL)
	}
}
