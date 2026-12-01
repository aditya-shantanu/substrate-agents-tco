package ateclient

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

// testPKI is a throwaway CA shaped like the cluster's: one CA that signs the
// router's serving certificate (DNS SAN) and the pod's client certificate
// (a SPIFFE ID as its only SAN, like the pod-identity signer's).
type testPKI struct {
	caCert *x509.Certificate
	caKey  *ecdsa.PrivateKey
	caPEM  []byte
}

func newPKI(t *testing.T) *testPKI {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "test-ca"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	return &testPKI{caCert: cert, caKey: key,
		caPEM: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})}
}

// issue returns the leaf as PEM (certificate, then PKCS8 key): the layout of
// a projected pod-certificate credential bundle.
func (p *testPKI) issue(t *testing.T, serial int64, mod func(*x509.Certificate)) []byte {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(serial),
		NotBefore:    time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage:    x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth, x509.ExtKeyUsageServerAuth},
	}
	mod(tmpl)
	der, err := x509.CreateCertificate(rand.Reader, tmpl, p.caCert, &key.PublicKey, p.caKey)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return append(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER})...)
}

// TestRouterMutualTLS drives the client configuration agentsim uses for the
// atenet router against a server that behaves like it: HTTPS only, TLS 1.3,
// a servicedns serving certificate, and a required client certificate whose
// SPIFFE ID is the caller's identity.
func TestRouterMutualTLS(t *testing.T) {
	const spiffe = "spiffe://cluster.local/ns/agent-sim/sa/default"
	pki := newPKI(t)
	dir := t.TempDir()
	caFile := filepath.Join(dir, "ca.crt")
	bundle := filepath.Join(dir, "credential-bundle.pem")
	if err := os.WriteFile(caFile, pki.caPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	id, _ := url.Parse(spiffe)
	if err := os.WriteFile(bundle, pki.issue(t, 2, func(c *x509.Certificate) { c.URIs = []*url.URL{id} }), 0o600); err != nil {
		t.Fatal(err)
	}

	serverPEM := pki.issue(t, 3, func(c *x509.Certificate) { c.DNSNames = []string{DefaultRouterServerName} })
	serverCert, err := tls.X509KeyPair(serverPEM, serverPEM)
	if err != nil {
		t.Fatal(err)
	}
	clientCAs := x509.NewCertPool()
	clientCAs.AddCert(pki.caCert)

	var gotID, gotTarget, gotHost string
	// In-memory connections (net.Pipe) instead of a socket: the handshake and
	// the HTTP exchange are the real ones, and the test needs no port.
	ln := &pipeListener{conns: make(chan net.Conn), done: make(chan struct{})}
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(r.TLS.PeerCertificates) > 0 && len(r.TLS.PeerCertificates[0].URIs) > 0 {
			gotID = r.TLS.PeerCertificates[0].URIs[0].String()
		}
		gotTarget, gotHost = r.Header.Get("ate-target-actor"), r.Host
		io.WriteString(w, "pong")
	})}
	go srv.Serve(tls.NewListener(ln, &tls.Config{
		MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{serverCert},
		ClientAuth: tls.RequireAndVerifyClientCert, ClientCAs: clientCAs,
	}))
	defer srv.Close()

	cfg, err := TLSConfig(caFile, bundle, DefaultRouterServerName)
	if err != nil {
		t.Fatal(err)
	}
	// Dial the test listener whatever the URL names, as cluster DNS would.
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
		DisableKeepAlives: true, TLSClientConfig: cfg,
		DialContext: ln.DialContext,
	}}
	req, _ := http.NewRequest(http.MethodPost, DefaultRouterURL+"/glutton.Glutton/Ping", nil)
	req.Header.Set("ate-target-actor", "agents-sim/sim-0001")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("request through mutual TLS: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if string(body) != "pong" {
		t.Fatalf("body = %q", body)
	}
	if gotID != spiffe {
		t.Errorf("server saw client identity %q, want %q", gotID, spiffe)
	}
	if gotTarget != "agents-sim/sim-0001" {
		t.Errorf("ate-target-actor = %q", gotTarget)
	}
	if gotHost != DefaultRouterServerName {
		t.Errorf("Host = %q, want the router's own name %q", gotHost, DefaultRouterServerName)
	}

	// A client with no certificate is what the old plain client amounted to:
	// the router must refuse it, so the test would catch a config that
	// silently stopped presenting one.
	bare := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
		DisableKeepAlives: true,
		TLSClientConfig:   &tls.Config{RootCAs: cfg.RootCAs, ServerName: DefaultRouterServerName},
		DialContext:       ln.DialContext,
	}}
	if resp, err := bare.Post(DefaultRouterURL+"/", "application/x-protobuf", nil); err == nil {
		resp.Body.Close()
		t.Error("a client without a certificate was served")
	}

	// A server name the certificate does not carry must fail verification.
	wrong, err := TLSConfig(caFile, bundle, "api.ate-system.svc")
	if err != nil {
		t.Fatal(err)
	}
	bad := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
		DisableKeepAlives: true, TLSClientConfig: wrong,
		DialContext: ln.DialContext,
	}}
	if resp, err := bad.Post(DefaultRouterURL+"/", "application/x-protobuf", nil); err == nil {
		resp.Body.Close()
		t.Error("the wrong server name verified")
	}
}

func TestTLSConfigErrors(t *testing.T) {
	dir := t.TempDir()
	if _, err := TLSConfig(filepath.Join(dir, "missing.crt"), filepath.Join(dir, "b.pem"), "x"); err == nil {
		t.Error("missing CA file accepted")
	}
	ca := filepath.Join(dir, "ca.crt")
	os.WriteFile(ca, newPKI(t).caPEM, 0o600)
	if _, err := TLSConfig(ca, filepath.Join(dir, "missing.pem"), "x"); err == nil {
		t.Error("missing credential bundle accepted")
	}
}

// pipeListener hands the server one end of a net.Pipe for every dial.
type pipeListener struct {
	conns chan net.Conn
	done  chan struct{}
	once  sync.Once
}

func (l *pipeListener) Accept() (net.Conn, error) {
	select {
	case c := <-l.conns:
		return c, nil
	case <-l.done:
		return nil, net.ErrClosed
	}
}
func (l *pipeListener) Close() error   { l.once.Do(func() { close(l.done) }); return nil }
func (l *pipeListener) Addr() net.Addr { return pipeAddr{} }

func (l *pipeListener) DialContext(ctx context.Context, _, _ string) (net.Conn, error) {
	client, server := net.Pipe()
	select {
	case l.conns <- server:
		return client, nil
	case <-l.done:
		return nil, net.ErrClosed
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

type pipeAddr struct{}

func (pipeAddr) Network() string { return "pipe" }
func (pipeAddr) String() string  { return "pipe" }
