package main

import (
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
)

const defaultSourceName = "github"

type sourceIdentity struct {
	Kind    string `json:"kind"`
	BaseURL string `json:"base_url"`
}

type sourceConfig struct {
	sourceIdentity
	Name                 string             `json:"name"`
	CABundle             string             `json:"ca_bundle"`
	TokenFile            string             `json:"token_file"`
	Repositories         []string           `json:"repositories"`
	ChangeRequestAuthors map[string][]int64 `json:"change_request_authors,omitempty"`
	client               *http.Client
}

var sourceName = regexp.MustCompile(`^[a-z0-9][a-z0-9.-]*$`)
var projectComponent = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]*$`)
var basePath = regexp.MustCompile(`^(?:/[A-Za-z0-9._~-]+)*/?$`)

func validGitLabProject(project string) bool {
	parts := strings.Split(project, "/")
	if len(parts) < 2 {
		return false
	}
	for _, part := range parts {
		if !projectComponent.MatchString(part) {
			return false
		}
	}
	return true
}

func canonicalSourceURL(raw string) (string, error) {
	invalid := errors.New("GitLab base_url must be an HTTPS URL with an optional relative root and no credentials, query, or fragment")
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Host == "" ||
		u.ForceQuery || u.RawQuery != "" || strings.Contains(raw, "#") ||
		u.RawPath != "" || !basePath.MatchString(u.Path) {
		return "", invalid
	}
	for _, part := range strings.Split(u.Path, "/") {
		if part == "." || part == ".." {
			return "", invalid
		}
	}
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	if ip, err := netip.ParseAddr(host); err == nil {
		host = ip.String()
		if ip.Is6() {
			if !strings.HasPrefix(u.Host, "[") || ip.Zone() != "" {
				return "", invalid
			}
			host = "[" + host + "]"
		} else if strings.HasPrefix(u.Host, "[") {
			return "", invalid
		}
	} else if !sourceName.MatchString(host) || strings.ContainsAny(u.Host, "[]") {
		return "", invalid
	}
	if port := u.Port(); port != "" {
		n, err := strconv.ParseUint(port, 10, 16)
		if err != nil || n == 0 {
			return "", invalid
		}
		if n != 443 {
			host += ":" + strconv.FormatUint(n, 10)
		}
	} else if strings.HasSuffix(u.Host, ":") {
		return "", invalid
	}
	return "https://" + host + strings.TrimSuffix(u.Path, "/"), nil
}

func (c *sourceConfig) validate() error {
	var validRepo func(string) bool
	switch c.Kind {
	case "github":
		if c.Name != defaultSourceName || c.BaseURL != "" {
			return errors.New("GitHub requires the name github and no base_url")
		}
		c.BaseURL, validRepo = "https://github.com", validRepository
	case "gitlab":
		var err error
		c.BaseURL, err = canonicalSourceURL(c.BaseURL)
		if err != nil {
			return err
		}
		if c.Name == "" {
			u, _ := url.Parse(c.BaseURL)
			c.Name = u.Hostname()
		}
		if c.Name == defaultSourceName {
			return errors.New("the source name github is reserved for github.com")
		}
		validRepo = validGitLabProject
	default:
		return errors.New("source kind must be github or gitlab")
	}
	if !sourceName.MatchString(c.Name) {
		return errors.New("source name must match [a-z0-9][a-z0-9.-]*")
	}
	if !filepath.IsAbs(c.TokenFile) || len(c.Repositories) == 0 {
		return errors.New("each source requires an absolute token_file path and at least one repository")
	}
	seen := make(map[string]bool)
	for _, repo := range c.Repositories {
		key := strings.ToLower(repo)
		if !validRepo(repo) || seen[key] {
			return errors.New("repositories must be distinct paths valid for the source kind")
		}
		seen[key] = true
	}
	for repo, ids := range c.ChangeRequestAuthors {
		if c.Kind != "gitlab" || !slices.Contains(c.Repositories, repo) {
			return errors.New("change_request_authors must name a configured GitLab repository")
		}
		idsSeen := make(map[int64]bool)
		for _, id := range ids {
			if id <= 0 || idsSeen[id] {
				return errors.New("change_request_authors requires distinct positive user IDs")
			}
			idsSeen[id] = true
		}
	}
	var err error
	c.client, err = sourceHTTPClient(c.CABundle)
	return err
}

func sourceHTTPClient(bundle string) (*http.Client, error) {
	client := newPollHTTPClient()
	if bundle == "" {
		return client, nil
	}
	if !filepath.IsAbs(bundle) {
		return nil, errors.New("ca_bundle must be an absolute path")
	}
	f, err := os.OpenFile(bundle, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, errors.New("cannot open ca_bundle")
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0022 != 0 {
		return nil, errors.New("ca_bundle must be a regular file not writable by group or others")
	}
	if uid := info.Sys().(*syscall.Stat_t).Uid; uid != 0 && uid != uint32(os.Geteuid()) {
		return nil, errors.New("ca_bundle must be owned by root or the gateway user")
	}
	const limit = 4 << 20
	pem, err := io.ReadAll(io.LimitReader(f, limit+1))
	if err != nil || len(pem) > limit {
		return nil, errors.New("cannot read bounded ca_bundle")
	}
	roots, err := x509.SystemCertPool()
	if err != nil {
		return nil, errors.New("cannot load system certificate roots")
	}
	if !roots.AppendCertsFromPEM(pem) {
		return nil, errors.New("ca_bundle contains no valid certificates")
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.TLSClientConfig = &tls.Config{RootCAs: roots}
	client.Transport = transport
	return client, nil
}
