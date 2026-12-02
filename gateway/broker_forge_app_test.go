package main

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

const fakeAppCheckRoute = "/v1/forge/app-check"

func forgeAppTestKey(t *testing.T) (*rsa.PrivateKey, []byte) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	return key, pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})
}

func forgeAppTestPost(t *testing.T, client *http.Client, nonce, kind string) (int, []byte) {
	t.Helper()
	req, err := http.NewRequest(http.MethodPost, "http://forge"+fakeAppCheckRoute, strings.NewReader(fmt.Sprintf(`{"repository":"owner/project","kind":%q}`, kind)))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-Niwa-Run", nonce)
	res, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	body, err := io.ReadAll(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	return res.StatusCode, body
}

func verifyForgeJWT(t *testing.T, key *rsa.PublicKey, auth string) {
	t.Helper()
	jwt := strings.Split(strings.TrimPrefix(auth, "Bearer "), ".")
	if len(jwt) != 3 || !strings.HasPrefix(auth, "Bearer ") {
		t.Error("missing App JWT")
		return
	}
	hdr, _ := base64.RawURLEncoding.DecodeString(jwt[0])
	claims, _ := base64.RawURLEncoding.DecodeString(jwt[1])
	sig, _ := base64.RawURLEncoding.DecodeString(jwt[2])
	digest := sha256.Sum256([]byte(jwt[0] + "." + jwt[1]))
	var got struct {
		Iss string `json:"iss"`
		Iat int64  `json:"iat"`
		Exp int64  `json:"exp"`
	}
	now := forgeClock().Unix()
	if !bytes.Contains(hdr, []byte(`"alg":"RS256"`)) || json.Unmarshal(claims, &got) != nil ||
		got.Iss != "456" || got.Iat > now || got.Iat < now-60 || got.Exp <= now || got.Exp > now+600 ||
		rsa.VerifyPKCS1v15(key, crypto.SHA256, digest[:], sig) != nil {
		t.Error("invalid App JWT")
	}
}

func forgeAppConfigure(t *testing.T, c *forgeConfig, inbox string, secret []byte) {
	t.Helper()
	c.AppID = 456
	c.AppKeyFile = filepath.Join(filepath.Dir(inbox), "app.pem")
	if err := os.WriteFile(c.AppKeyFile, secret, 0600); err != nil {
		t.Fatal(err)
	}
}

func forgeAppGrant(t *testing.T, inbox, kind string) {
	t.Helper()
	grant := bytes.ReplaceAll(forgeGolden(t, "forge-grant"), []byte(`"pr_update"`), []byte(fmt.Sprintf("%q", kind)))
	if err := os.WriteFile(grantPath(inbox, fakeNonce), grant, 0640); err != nil {
		t.Fatal(err)
	}
}

func TestForgeAppSocketMintsAndRevokesScopedTokens(t *testing.T) {
	key, secret := forgeAppTestKey(t)
	for _, tc := range []struct {
		kind string
		want map[string]string
	}{
		{"merge", map[string]string{"contents": "write", "pull_requests": "read", "administration": "read"}},
		{"dispatch", map[string]string{"actions": "write", "contents": "read", "administration": "read"}},
	} {
		t.Run(tc.kind, func(t *testing.T) {
			const repoPath = "/repos/owner/project"
			var mu sync.Mutex
			var calls []string
			var minted int
			var token string
			c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				defer mu.Unlock()
				call := r.Method + " " + r.URL.Path
				calls = append(calls, call)
				auth := r.Header.Get("Authorization")
				switch call {
				case "GET " + repoPath + "/installation", "POST /app/installations/82/access_tokens":
					verifyForgeJWT(t, &key.PublicKey, auth)
				default:
					if token == "" || auth != "Bearer "+token {
						t.Error("request did not use this operation's installation token")
					}
				}
				switch call {
				case "GET " + repoPath + "/installation":
					fmt.Fprint(w, `{"id":82,"app_id":456,"permissions":{"contents":"write","pull_requests":"read","actions":"write","administration":"read"},"suspended_at":null}`)
				case "POST /app/installations/82/access_tokens":
					var scope struct {
						Repositories []string          `json:"repositories"`
						Permissions  map[string]string `json:"permissions"`
					}
					dec := json.NewDecoder(r.Body)
					dec.DisallowUnknownFields()
					if dec.Decode(&scope) != nil || !reflect.DeepEqual(scope.Repositories, []string{"project"}) || !reflect.DeepEqual(scope.Permissions, tc.want) {
						t.Error("token not scoped to the exact repository and permissions")
					}
					minted++
					token = fmt.Sprintf("fake-installation-secret-%d", minted)
					w.WriteHeader(http.StatusCreated)
					json.NewEncoder(w).Encode(map[string]any{"token": token, "permissions": tc.want,
						"repositories": []any{map[string]string{"full_name": "owner/project"}}})
				case "GET " + repoPath + "/rulesets":
					if r.URL.Query().Get("includes_parents") != "true" {
						t.Error("inherited rulesets were not requested")
					}
					fmt.Fprint(w, `[{"id":9,"source_type":"Organization"}]`)
				case "GET " + repoPath + "/rulesets/9":
					fmt.Fprint(w, `{"id":9,"bypass_actors":[{"actor_id":789,"actor_type":"Integration"}],"current_user_can_bypass":"never"}`)
				case "POST /graphql":
					fmt.Fprint(w, `{"data":{"repository":{"branchProtectionRules":{"pageInfo":{"hasNextPage":false},"nodes":[{"bypassPullRequestAllowances":{"pageInfo":{"hasNextPage":false},"nodes":[]},"bypassForcePushAllowances":{"pageInfo":{"hasNextPage":false},"nodes":[]}}]}}}}`)
				case "DELETE /installation/token":
					w.WriteHeader(http.StatusNoContent)
				default:
					t.Error("unexpected App request")
					http.Error(w, "unexpected App request", 500)
				}
			})
			forgeAppConfigure(t, c.Forge, inbox, secret)
			forgeAppGrant(t, inbox, tc.kind)
			if tc.kind == "dispatch" {
				c.Forge.PATFile = ""
				c.Forge.Repositories["owner/project"] = forgeRepository{}
			}
			b, model := startTestBroker(t, c, inbox, forgeClock)
			if route := b.heartbeat().Routes["forge"]; route.AppConfigured == nil || !*route.AppConfigured || route.KeyConfigured != (tc.kind == "merge") {
				t.Fatal("heartbeat did not distinguish PAT from App configuration")
			}
			forge := brokerClient(t, c.Forge.Socket)
			for _, refused := range []struct {
				client *http.Client
				nonce  string
			}{{model, fakeNonce}, {forge, "unknown-nonce"}} {
				if status, _ := forgeAppTestPost(t, refused.client, refused.nonce, tc.kind); status != 403 {
					t.Fatalf("unauthorized App check: HTTP %d", status)
				}
			}
			for i := 0; i < 2; i++ {
				if status, data := forgeAppTestPost(t, forge, fakeNonce, tc.kind); status != 200 || strings.TrimSpace(string(data)) != `{"ready":true}` {
					t.Fatalf("App check did not report readiness (HTTP %d)", status)
				}
			}
			one := []string{"GET " + repoPath + "/installation", "POST /app/installations/82/access_tokens", "GET " + repoPath + "/rulesets",
				"GET " + repoPath + "/rulesets/9", "POST /graphql", "DELETE /installation/token"}
			mu.Lock()
			defer mu.Unlock()
			if minted != 2 || !reflect.DeepEqual(calls, append(one, one...)) {
				t.Fatalf("wanted a fresh token with revocation for each check; got %v", calls)
			}
		})
	}
}

func TestForgeAppSocketRefusalsAreCredentialFree(t *testing.T) {
	_, secret := forgeAppTestKey(t)
	const token = "fake-installation-secret"
	const installation = `{"id":82,"app_id":456,"permissions":{"contents":"write","pull_requests":"read","administration":"read"}}`
	const minted = `{"token":"` + token + `","permissions":{"contents":"write","pull_requests":"read","administration":"read","metadata":"read"},"repositories":[{"full_name":"owner/project"}]}`
	const noProtection = `{"data":{"repository":{"branchProtectionRules":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}`
	for _, tc := range []struct {
		name, path, body, code, fix  string
		upstreamStatus, socketStatus int
		revokes                      int
	}{
		{"missing installation", "/repos/owner/project/installation", "", "app_installation_missing", "Install the GitHub App on this repository.", 404, 409, 0},
		{"missing permission", "/repos/owner/project/installation", strings.Replace(installation, `"contents":"write"`, `"contents":"read"`, 1), "app_permission_missing", "Grant the GitHub App repository permission contents: write.", 200, 409, 0},
		{"inherited ruleset bypass", "/repos/owner/project/rulesets/9", `{"id":9,"bypass_actors":[{"actor_id":456,"actor_type":"Integration"}]}`, "app_ruleset_bypass", "Remove the GitHub App from the repository's ruleset bypass lists (including inherited rulesets).", 200, 409, 1},
		{"hidden ruleset bypass evidence", "/repos/owner/project/rulesets/9", `{"id":9}`, "app_bypass_unverified", "Give the gateway visibility", 200, 503, 1},
		{"later branch protection bypass", "/graphql", `{"data":{"repository":{"branchProtectionRules":{"pageInfo":{"hasNextPage":false},"nodes":[{"bypassPullRequestAllowances":{"pageInfo":{"hasNextPage":false},"nodes":[]},"bypassForcePushAllowances":{"pageInfo":{"hasNextPage":false},"nodes":[{"actor":{"__typename":"App","databaseId":456}}]}}]}}}}`, "app_protection_bypass", "Remove the GitHub App from the repository's branch protection bypass lists.", 200, 409, 1},
		{"partial GraphQL result", "/graphql", strings.Replace(noProtection, `{"data"`, `{"errors":[{"message":"`+token+`"}],"data"`, 1), "app_bypass_unverified", "Give the gateway visibility", 200, 503, 1},
		{"overbroad token", "/app/installations/82/access_tokens", strings.Replace(minted, `"metadata":"read"`, `"metadata":"read","actions":"write"`, 1), "app_token_scope_unknown", "Verify the installation issues tokens", 201, 503, 1},
		{"wrong repository", "/app/installations/82/access_tokens", strings.Replace(minted, "owner/project", "other/project", 1), "app_token_scope_unknown", "Verify the installation issues tokens", 201, 503, 1},
		{"revoke failure", "/installation/token", "", "app_revoke_failed", "Check GitHub App token revocation before retrying.", 500, 503, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var mu sync.Mutex
			var revokes, queries int
			var appJWT string
			c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				defer mu.Unlock()
				switch r.Method + " " + r.URL.Path {
				case "GET /repos/owner/project/installation":
					appJWT = strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
				case "DELETE /installation/token":
					revokes++
					if r.Header.Get("Authorization") != "Bearer "+token {
						t.Error("cleanup did not revoke the minted token")
					}
				case "POST /graphql":
					queries++
					if tc.name == "later branch protection bypass" && queries == 1 {
						fmt.Fprint(w, `{"data":{"repository":{"branchProtectionRules":{"pageInfo":{"hasNextPage":true,"endCursor":"next-page"},"nodes":[]}}}}`)
						return
					}
					if tc.name == "later branch protection bypass" {
						var payload struct{ Variables map[string]string }
						if json.NewDecoder(r.Body).Decode(&payload) != nil || payload.Variables["after"] != "next-page" {
							t.Error("next branch protection page did not use the cursor")
						}
					}
				}
				if r.URL.Path == tc.path {
					w.WriteHeader(tc.upstreamStatus)
					body := tc.body
					if body == "" {
						body = string(secret) + " " + token + " " + appJWT
					}
					fmt.Fprint(w, body)
					return
				}
				switch r.URL.Path {
				case "/repos/owner/project/installation":
					fmt.Fprint(w, installation)
				case "/app/installations/82/access_tokens":
					w.WriteHeader(201)
					fmt.Fprint(w, minted)
				case "/repos/owner/project/rulesets":
					fmt.Fprint(w, `[{"id":9,"source_type":"Organization"}]`)
				case "/repos/owner/project/rulesets/9":
					fmt.Fprint(w, `{"id":9,"enforcement":"active","current_user_can_bypass":"never"}`)
				case "/graphql":
					fmt.Fprint(w, noProtection)
				case "/installation/token":
					w.WriteHeader(204)
				default:
					t.Error("unexpected App request")
					w.WriteHeader(500)
				}
			})
			forgeAppConfigure(t, c.Forge, inbox, secret)
			forgeAppGrant(t, inbox, "merge")
			b, _ := startTestBroker(t, c, inbox, forgeClock)
			status, body := forgeAppTestPost(t, brokerClient(t, c.Forge.Socket), fakeNonce, "merge")
			var failure struct {
				Error struct{ Type, Message string }
			}
			if status != tc.socketStatus || json.Unmarshal(body, &failure) != nil || failure.Error.Type != tc.code || !strings.HasPrefix(failure.Error.Message, tc.fix) {
				t.Fatalf("expected %s and its fix, got HTTP %d (%s)", tc.code, status, failure.Error.Type)
			}
			heartbeat, err := json.Marshal(b.heartbeat())
			files, fileErr := os.ReadDir(defaultStateDir(inbox))
			if err != nil || fileErr != nil {
				t.Fatal("could not read gateway outputs")
			}
			mu.Lock()
			defer mu.Unlock()
			for _, output := range [][]byte{body, heartbeat} {
				if appJWT == "" || bytes.Contains(output, []byte(appJWT)) || bytes.Contains(output, []byte(token)) || bytes.Contains(output, []byte("PRIVATE KEY")) {
					t.Fatal("App credential appeared in broker output")
				}
			}
			for _, file := range files {
				if strings.HasPrefix(file.Name(), "forge-") {
					t.Fatal("a readiness check wrote an operation intent")
				}
			}
			if revokes != tc.revokes {
				t.Fatalf("revocation count = %d, want %d", revokes, tc.revokes)
			}
		})
	}
}

func TestForgeAppStartupRefusesUnsafeKeys(t *testing.T) {
	_, secret := forgeAppTestKey(t)
	c, inbox := forgeTestConfig(t, func(http.ResponseWriter, *http.Request) { t.Error("startup reached fake GitHub") })
	forgeAppConfigure(t, c.Forge, inbox, secret)
	refused := func(why string) {
		t.Helper()
		b, err := openBroker(c, inbox, defaultStateDir(inbox), true, forgeClock)
		if err == nil {
			b.close()
			t.Fatal("started with an unsafe App key")
		}
		if !strings.Contains(err.Error(), why) || strings.Contains(err.Error(), "PRIVATE KEY") {
			t.Fatal("unexpected or credential-bearing startup refusal")
		}
	}
	c.Isolation = "same_user"
	refused("requires an isolated gateway")
	c.Isolation = "container"
	if err := os.Chmod(c.Forge.AppKeyFile, 0640); err != nil {
		t.Fatal(err)
	}
	refused("mode 0600 or stricter")
	shared := filepath.Join(inbox, "shared.pem")
	if err := os.WriteFile(shared, secret, 0600); err != nil {
		t.Fatal(err)
	}
	c.Forge.AppKeyFile = filepath.Join(filepath.Dir(inbox), "alias.pem")
	if err := os.Symlink(shared, c.Forge.AppKeyFile); err != nil {
		t.Fatal(err)
	}
	refused("outside shared broker directories")
}

func TestForgeAppRevokesWhenCallerDisconnectsDuringMint(t *testing.T) {
	_, secret := forgeAppTestKey(t)
	minting, releaseMint, revoked := make(chan struct{}), make(chan struct{}), make(chan struct{})
	var release sync.Once
	c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.Method + " " + r.URL.Path {
		case "GET /repos/owner/project/installation":
			fmt.Fprint(w, `{"id":82,"app_id":456,"permissions":{"actions":"write","contents":"read","administration":"read"}}`)
		case "POST /app/installations/82/access_tokens":
			close(minting)
			<-releaseMint
			w.WriteHeader(201)
			fmt.Fprint(w, `{"token":"fake-canceled-installation-token","permissions":{"actions":"write","contents":"read","administration":"read"},"repositories":[{"full_name":"owner/project"}]}`)
		case "DELETE /installation/token":
			if r.Header.Get("Authorization") != "Bearer fake-canceled-installation-token" {
				t.Error("did not revoke the token from the canceled check")
			}
			w.WriteHeader(204)
			close(revoked)
		default:
			w.WriteHeader(503)
		}
	})
	forgeAppConfigure(t, c.Forge, inbox, secret)
	forgeAppGrant(t, inbox, "dispatch")
	startTestBroker(t, c, inbox, forgeClock)
	defer release.Do(func() { close(releaseMint) })
	client := brokerClient(t, c.Forge.Socket)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://forge"+fakeAppCheckRoute, strings.NewReader(`{"repository":"owner/project","kind":"dispatch"}`))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("X-Niwa-Run", fakeNonce)
	done := make(chan error, 1)
	go func() {
		response, err := client.Do(request)
		if response != nil {
			response.Body.Close()
		}
		done <- err
	}()
	select {
	case <-minting:
	case err := <-done:
		t.Fatalf("check ended before requesting a token: %v", err)
	case <-time.After(5 * time.Second):
		t.Fatal("check did not request a token")
	}
	cancel()
	if err := <-done; err == nil {
		t.Fatal("caller did not cancel before minting completed")
	}
	release.Do(func() { close(releaseMint) })
	select {
	case <-revoked:
	case <-time.After(5 * time.Second):
		t.Fatal("installation token not revoked after caller canceled")
	}
}
