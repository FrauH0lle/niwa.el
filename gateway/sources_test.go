package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"io/fs"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func writeSourceConfig(t *testing.T, path string, sources ...sourceConfig) {
	t.Helper()
	if err := writeJSON(filepath.Dir(path), path, config{
		Inbox: filepath.Join(filepath.Dir(path), "inbox"), PollInterval: "30s", Sources: sources,
	}); err != nil {
		t.Fatal(err)
	}
}

func TestSourceConfigRefusals(t *testing.T) {
	_, token, path := testConfig(t, testRepo)
	bundle := filepath.Join(t.TempDir(), "writable.pem")
	writeFixture(t, bundle, []byte("not a CA"), 0600)
	if err := os.Chmod(bundle, 0664); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name, reason string
		change       func(*sourceConfig)
	}{
		{"duplicate", "source names must be distinct", func(c *sourceConfig) {
			c.Kind, c.Name, c.BaseURL, c.Repositories = "github", "github", "", []string{testRepo}
		}},
		{"uppercase", "source name must match", func(c *sourceConfig) { c.Name = "Forge" }},
		{"separator", "source name must match", func(c *sourceConfig) { c.Name = "forge:lab" }},
		{"reserved", "reserved", func(c *sourceConfig) { c.Name = "github" }},
		{"GitHub override", "no base_url", func(c *sourceConfig) { c.Kind, c.Name = "github", "github" }},
		{"HTTP", "HTTPS URL", func(c *sourceConfig) { c.BaseURL = "http://lab.example.test" }},
		{"userinfo", "HTTPS URL", func(c *sourceConfig) { c.BaseURL = "https://someone:password@lab.example.test" }},
		{"query", "HTTPS URL", func(c *sourceConfig) { c.BaseURL += "?token=example" }},
		{"escaped root", "HTTPS URL", func(c *sourceConfig) { c.BaseURL += "/%2e%2e" }},
		{"dot segment", "HTTPS URL", func(c *sourceConfig) { c.BaseURL += "/../apps" }},
		{"bad project path", "distinct paths", func(c *sourceConfig) { c.Repositories = []string{"group/../project"} }},
		{"case duplicate", "distinct paths", func(c *sourceConfig) { c.Repositories = []string{"org/group/project", "ORG/group/project"} }},
		{"writable CA", "not writable by group or others", func(c *sourceConfig) { c.CABundle = bundle }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			candidate := sourceConfig{sourceIdentity: sourceIdentity{"gitlab", "https://lab.example.test"},
				Name: "lab", TokenFile: token, Repositories: []string{"group/subgroup/project"}}
			tc.change(&candidate)
			writeSourceConfig(t, path, append(githubTestConfig(token, testRepo), candidate)...)
			if _, _, err := readConfig(path); err == nil || !strings.Contains(err.Error(), tc.reason) {
				t.Fatalf("expected %q refusal, got %v", tc.reason, err)
			}
		})
	}
	if err := os.Chmod(bundle, 0644); err != nil {
		t.Fatal(err)
	}
	writeSourceConfig(t, path, sourceConfig{sourceIdentity: sourceIdentity{"gitlab", "https://lab.example.test"},
		TokenFile: token, Repositories: []string{"group/subgroup/project"}, CABundle: bundle})
	if _, _, err := readConfig(path); err == nil || !strings.Contains(err.Error(), "no valid certificates") {
		t.Fatalf("expected invalid PEM refusal, got %v", err)
	}
}

func TestGatewayScrubsEveryPollingToken(t *testing.T) {
	inbox, _, path := testConfig(t, testRepo, "owner/other")
	configureTestGitLab(t, path, "sibling", "https://git.example.test", true)
	g, err := openGateway(path, func(cfg sourceConfig, token string) source {
		return namedTestSource{func(_ context.Context, repo, _ string) (Batch, error) {
			switch {
			case token == testToken && repo == testRepo:
				return Batch{Observations: []Observation{observedPR("Echo of " + siblingToken)}}, nil
			case token == siblingToken:
				return Batch{Checkpoint: "Echo of " + testToken}, nil
			default:
				return Batch{Observations: []Observation{observedPR("Allowed")}, Checkpoint: "safe"}, nil
			}
		}, cfg.Name}
	}, func() time.Time { return testTime }, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	var status heartbeat
	if err := readState(filepath.Join(inbox, "gateway.json"), &status); err != nil {
		t.Fatal(err)
	}
	if status.Repositories["github:"+testRepo].LastError != "source observation contains credential material" ||
		status.Repositories["sibling:"+testRepo].LastError != "source checkpoint contains credential material" ||
		status.Repositories["github:owner/other"].LastSuccess == nil {
		t.Fatal("did not reject both echoes and publish the unrelated safe result")
	}
	published, err := os.ReadDir(filepath.Join(inbox, "new"))
	if err != nil || len(published) != 1 {
		t.Fatalf("expected exactly one safe entry, got %d (%v)", len(published), err)
	}
	if err := filepath.WalkDir(inbox, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		data, err := os.ReadFile(path)
		if bytes.Contains(data, []byte(testToken)) || bytes.Contains(data, []byte(siblingToken)) {
			return errors.New("gateway output contains a polling token")
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
}

func testSourceTLS(t *testing.T, label string) (string, string) {
	t.Helper()
	pub, caKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	ca := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: label},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), BasicConstraintsValid: true, IsCA: true,
		KeyUsage: x509.KeyUsageCertSign}
	caDER, err := x509.CreateCertificate(rand.Reader, ca, ca, pub, caKey)
	if err != nil {
		t.Fatal(err)
	}
	leafPub, leafKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), NotBefore: ca.NotBefore, NotAfter: ca.NotAfter,
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)}}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, ca, leafPub, caKey)
	if err != nil {
		t.Fatal(err)
	}
	bundle := filepath.Join(t.TempDir(), "ca.pem")
	writeFixture(t, bundle, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}), 0644)
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{leafDER}, PrivateKey: leafKey}}}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv.URL, bundle
}

func TestSourceCATrust(t *testing.T) {
	const systemURL = "NIWA_TEST_SYSTEM_CA_URL"
	if os.Getenv(systemURL) == "" {
		u, bundle := testSourceTLS(t, "fixture system CA")
		// Go caches system roots process-wide. Set an offline system store before first use.
		cmd := exec.Command(os.Args[0], "-test.run=^TestSourceCATrust$")
		cmd.Env = append(os.Environ(), systemURL+"="+u, "SSL_CERT_FILE="+bundle, "SSL_CERT_DIR="+t.TempDir())
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("isolated TLS checks failed: %v\n%s", err, output)
		}
		return
	}
	privateURL, privateCA := testSourceTLS(t, "fixture private instance CA")
	_, token, path := testConfig(t, testRepo)
	writeSourceConfig(t, path,
		sourceConfig{sourceIdentity: sourceIdentity{"gitlab", privateURL + "/gitlab/"},
			Name: "own", TokenFile: token, Repositories: []string{"group/subgroup/project"}, CABundle: privateCA},
		sourceConfig{sourceIdentity: sourceIdentity{"gitlab", privateURL},
			TokenFile: token, Repositories: []string{"group/subgroup/project"}},
	)
	_, err := openGateway(path, func(cfg sourceConfig, _ string) source {
		check := func(target string) error {
			res, err := cfg.client.Get(target)
			if err == nil {
				res.Body.Close()
				if res.StatusCode != http.StatusNoContent {
					t.Fatalf("unexpected fixture response %d", res.StatusCode)
				}
			}
			return err
		}
		if cfg.Name == "own" {
			if err := check(cfg.BaseURL); err != nil {
				t.Fatal(err)
			}
			transport := cfg.client.Transport.(*http.Transport)
			// Use the same socket but verify the different host from the request URL.
			wrongHost := transport.Clone()
			wrongHost.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, network, strings.TrimPrefix(privateURL, "https://"))
			}
			wrongHost.Proxy = nil
			cfg.client.Transport = wrongHost
			var hostname x509.HostnameError
			if err := check("https://wrong.example.test/gitlab"); !errors.As(err, &hostname) {
				t.Fatalf("expected a hostname failure, got %v", err)
			}
			cfg.client.Transport = transport
		} else {
			if cfg.Name != "127.0.0.1" {
				t.Fatalf("default instance name included more than the hostname: %q", cfg.Name)
			}
			var untrusted x509.UnknownAuthorityError
			if err := check(cfg.BaseURL); !errors.As(err, &untrusted) {
				t.Fatalf("expected the sibling to reject the private CA, got %v", err)
			}
		}
		if err := check(os.Getenv(systemURL)); err != nil {
			t.Fatalf("system trust lost for %s: %v", cfg.Name, err)
		}
		return nil
	}, time.Now, true)
	if err != nil {
		t.Fatal(err)
	}
}
