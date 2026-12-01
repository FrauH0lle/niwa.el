package main

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"
)

func newPollHTTPClient() *http.Client {
	// Use the system TLS trust roots and never follow a credentialed redirect.
	return &http.Client{Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}}
}

func newPollGET(ctx context.Context, target, host, pathPrefix string) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil || req.URL.Scheme != "https" || req.URL.Host != host || !strings.HasPrefix(req.URL.Path, pathPrefix) {
		return nil, errors.New("invalid poll request destination")
	}
	req.Header.Set("User-Agent", "niwa-gateway")
	return req, nil
}

type pollPacer struct {
	now           func() time.Time
	notBefore     time.Time
	backoff       time.Duration
	rateRemaining *int
}

func secondsHeader(value string) time.Duration {
	n, err := strconv.ParseUint(value, 10, 32)
	if err != nil {
		return 0
	}
	return time.Duration(n) * time.Second
}

func (p *pollPacer) wait(ctx context.Context) error {
	if delay := p.notBefore.Sub(p.now()); delay > 0 {
		timer := time.NewTimer(delay)
		defer timer.Stop()
		select {
		case <-timer.C:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

func (p *pollPacer) observe(retryAfter, remaining, reset string, interval time.Duration, throttled bool) {
	now := p.now()
	retry := secondsHeader(retryAfter)
	if date, err := http.ParseTime(retryAfter); err == nil {
		retry = max(0, date.Sub(now))
	}
	if n, err := strconv.Atoi(remaining); err == nil && n >= 0 {
		p.rateRemaining = &n
		if n == 0 {
			if epoch, err := strconv.ParseInt(reset, 10, 64); err == nil {
				retry = max(retry, time.Unix(epoch, 0).Sub(now))
			}
			if retry <= 0 {
				retry = time.Minute
			}
		}
	}
	if throttled {
		p.backoff = min(15*time.Minute, max(time.Minute, 2*p.backoff))
		if retry == 0 {
			retry = p.backoff
		}
	} else {
		p.backoff = 0
	}
	p.notBefore = now.Add(max(retry, interval))
}
