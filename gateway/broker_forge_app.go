package main

import (
	"context"
	"crypto"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"net/http"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

const forgeAppCheckRoute = "/v1/forge/app-check"

type forgeApp struct {
	id  int64
	key *rsa.PrivateKey
}

func loadForgeApp(c *forgeConfig, b *broker, shared []string) (*forgeApp, error) {
	if b.config.Isolation != "container" && b.config.Isolation != "separate_user" {
		return nil, errors.New("GitHub App requires an isolated gateway")
	}
	if c.AppID <= 0 || !filepath.IsAbs(c.AppKeyFile) {
		return nil, errors.New("GitHub App requires app_id and an absolute app_key_file")
	}
	secret, err := readBrokerCredential(c.AppKeyFile, "GitHub App key", shared...)
	if err != nil {
		return nil, err
	}
	if b.isModelKey(secret) {
		return nil, errors.New("invalid or shared broker credential material")
	}
	invalid := errors.New("GitHub App key must be an RSA private key PEM of at least 2048 bits")
	block, rest := pem.Decode([]byte(secret))
	if block == nil || block.Type != "RSA PRIVATE KEY" || len(rest) != 0 {
		return nil, invalid
	}
	key, err := x509.ParsePKCS1PrivateKey(block.Bytes)
	if err != nil || key.N.BitLen() < 2048 {
		return nil, invalid
	}
	return &forgeApp{id: c.AppID, key: key}, nil
}

func (a *forgeApp) jwt(now time.Time) (string, error) {
	encode := base64.RawURLEncoding.EncodeToString
	claims := fmt.Sprintf(`{"iss":%q,"iat":%d,"exp":%d}`, strconv.FormatInt(a.id, 10), now.Unix()-60, now.Unix()+9*60)
	input := encode([]byte(`{"alg":"RS256","typ":"JWT"}`)) + "." + encode([]byte(claims))
	digest := sha256.Sum256([]byte(input))
	sig, err := rsa.SignPKCS1v15(nil, a.key, crypto.SHA256, digest[:])
	if err != nil {
		return "", err
	}
	return input + "." + encode(sig), nil
}

type forgeAppIssue struct {
	status        int
	code, message string
}

func (e forgeAppIssue) Error() string { return e.message }

var (
	appUnconfigured = forgeAppIssue{409, "app_not_configured", "Configure the GitHub App on the isolated gateway."}
	appMissing      = forgeAppIssue{409, "app_installation_missing", "Install the GitHub App on this repository."}
	appSuspended    = forgeAppIssue{409, "app_installation_suspended", "Unsuspend the GitHub App installation."}
	appUnavailable  = forgeAppIssue{503, "app_check_unavailable", "Restore the gateway's GitHub App API access and check again."}
	appScopeUnknown = forgeAppIssue{503, "app_token_scope_unknown", "Verify the installation issues tokens for only the requested repository and permissions."}
	appRevokeFailed = forgeAppIssue{503, "app_revoke_failed", "Check GitHub App token revocation before retrying."}
)

func appPermissions(kind string) map[string]string {
	switch kind {
	case "merge":
		return map[string]string{"contents": "write", "pull_requests": "read", "administration": "read"}
	case "dispatch":
		return map[string]string{"actions": "write", "contents": "read", "administration": "read"}
	}
	return nil
}

func (f *forgeBroker) serveAppCheck(w http.ResponseWriter, r *http.Request) {
	var fields brokerObject
	if readBoundedJSON(r.Body, 1024, &fields) != nil || len(fields) != 2 {
		modelError(w, 400, "invalid_request_error", "invalid GitHub App check")
		return
	}
	repo, kind := strings.ToLower(fields.text("repository")), fields.text("kind")
	if !validRepository(repo) || appPermissions(kind) == nil {
		modelError(w, 400, "invalid_request_error", "invalid GitHub App check")
		return
	}
	scope, ok := f.grantScope(r.Header.Get("X-Niwa-Run"))
	if len(r.Header.Values("X-Niwa-Run")) != 1 || !ok || !strings.EqualFold(scope.Repository, repo) || !slices.Contains(scope.Operations, kind) {
		modelError(w, 403, "permission_error", "GitHub App check not authorized")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	if err := f.checkAppReadiness(ctx, repo, kind); err != nil {
		var issue forgeAppIssue
		if !errors.As(err, &issue) {
			issue = appUnavailable
		}
		modelError(w, issue.status, issue.code, issue.message)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write([]byte("{\"ready\":true}\n"))
}

func (f *forgeBroker) checkAppReadiness(ctx context.Context, repo, kind string) error {
	return f.withAppToken(ctx, repo, kind, nil)
}

func (f *forgeBroker) withAppToken(ctx context.Context, repo, kind string, use func(string) error) (err error) {
	if f.app == nil {
		return appUnconfigured
	}
	permissions := appPermissions(kind)
	if _, ok := f.broker.config.Forge.Repositories[repo]; !ok || permissions == nil {
		return forgeAppIssue{403, "permission_error", "GitHub App operation not authorized"}
	}
	jwt, err := f.app.jwt(f.broker.now())
	if err != nil {
		return appUnavailable
	}
	apiRepo := "/repos/" + repo
	var installation struct {
		ID          int64             `json:"id"`
		AppID       int64             `json:"app_id"`
		Permissions map[string]string `json:"permissions"`
		SuspendedAt *time.Time        `json:"suspended_at"`
	}
	status := f.appJSON(ctx, jwt, http.MethodGet, apiRepo+"/installation", nil, 200, &installation)
	if status == 404 {
		return appMissing
	}
	if status != 200 || installation.ID <= 0 || installation.AppID != f.app.id || installation.Permissions == nil {
		return appUnavailable
	}
	if installation.SuspendedAt != nil {
		return appSuspended
	}
	for _, name := range []string{"contents", "pull_requests", "actions", "administration"} {
		level := permissions[name]
		actual := installation.Permissions[name]
		if level != "" && actual != level && !(level == "read" && actual == "write") {
			return forgeAppIssue{409, "app_permission_missing", fmt.Sprintf("Grant the GitHub App repository permission %s: %s.", name, level)}
		}
	}
	owner, name, _ := strings.Cut(repo, "/")
	payload := map[string]any{"repositories": []string{name}, "permissions": permissions}
	var minted struct {
		Token        string            `json:"token"`
		Permissions  map[string]string `json:"permissions"`
		Selection    string            `json:"repository_selection"`
		Repositories []appRepository   `json:"repositories"`
	}
	if ctx.Err() != nil {
		return appUnavailable
	}
	// Once GitHub may have minted a token, caller cancellation must not discard it before revocation.
	status = f.appJSON(context.WithoutCancel(ctx), jwt, http.MethodPost, fmt.Sprintf("/app/installations/%d/access_tokens", installation.ID), payload, 201, &minted)
	if minted.Token == "" || strings.IndexFunc(minted.Token, func(c rune) bool { return c <= ' ' || c >= 127 }) >= 0 {
		return appUnavailable
	}
	defer func() {
		if f.appJSON(context.WithoutCancel(ctx), minted.Token, http.MethodDelete, "/installation/token", nil, 204, nil) != 204 {
			err = appRevokeFailed
		}
	}()
	if status != 201 {
		return appUnavailable
	}
	for name, level := range minted.Permissions {
		if permissions[name] != level && !(name == "metadata" && level == "read") {
			return appScopeUnknown
		}
	}
	for name, level := range permissions {
		if minted.Permissions[name] != level {
			return appScopeUnknown
		}
	}
	if minted.Selection != "" && minted.Selection != "selected" || !f.appTokenRepository(ctx, minted.Token, repo, minted.Repositories) {
		return appScopeUnknown
	}
	if err := f.checkAppBypass(ctx, minted.Token, apiRepo, owner, name); err != nil {
		return err
	}
	if ctx.Err() != nil {
		return appUnavailable
	}
	if use != nil {
		return use(minted.Token)
	}
	return nil
}

type appRepository struct {
	FullName string `json:"full_name"`
}

func (f *forgeBroker) appTokenRepository(ctx context.Context, token, repo string, repositories []appRepository) bool {
	if repositories == nil {
		var listing struct {
			TotalCount   int             `json:"total_count"`
			Repositories []appRepository `json:"repositories"`
		}
		if f.appJSON(ctx, token, http.MethodGet, "/installation/repositories?per_page=2", nil, 200, &listing) != 200 || listing.TotalCount != 1 {
			return false
		}
		repositories = listing.Repositories
	}
	return len(repositories) == 1 && strings.EqualFold(repositories[0].FullName, repo)
}

func (f *forgeBroker) appJSON(ctx context.Context, token, method, path string, input any, want int, output any) int {
	var body []byte
	if input != nil {
		body, _ = json.Marshal(input)
	}
	response, err := f.github(ctx, token, method, path, body)
	if err != nil {
		return 0
	}
	defer response.Body.Close()
	if response.StatusCode == want && output != nil && readBoundedJSON(response.Body, 1<<20, output) != nil {
		return 0
	}
	return response.StatusCode
}
