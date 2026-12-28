package main

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// The original parent pipe owns the lifetime of this process. Only this
// fixed command is accepted. No paths, controllers, endpoints or JSON from
// a subsequent frame can replace the validated session configuration.
func readNodeLease(reader *bufio.Reader, renew chan<- struct{}, cancel context.CancelFunc) {
	defer cancel()
	for {
		line, err := reader.ReadSlice('\n')
		if err != nil {
			return
		}
		if string(line) == "renew-upstream\n" {
			select {
			case renew <- struct{}{}:
			default: // Never block detection of EOF behind a pending renewal.
			}
		}
	}
}

type renewalLimiter struct {
	count int
	last  time.Time
}

func (l *renewalLimiter) allow(now time.Time) bool {
	if l.count >= 2 || (l.count > 0 && now.Sub(l.last) < 5*time.Minute) {
		return false
	}
	l.count++
	l.last = now
	return true
}

// Reload only the current unprivileged core's existing -f file. With
// force=false Mihomo replaces the outbound adapters without recreating the
// authenticated SOCKS listener. The pinned gateway and physical interface
// remain identical. 204 is an acknowledgement, never a health verdict.
func reloadNodeAdapter(ctx context.Context, port uint16, token string) bool {
	if port == 0 || len(token) < 32 || ctx.Err() != nil {
		return false
	}
	endpoint := "http://" + net.JoinHostPort("127.0.0.1", strconv.Itoa(int(port))) + "/configs?force=false"
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, endpoint, strings.NewReader("{}"))
	if err != nil {
		return false
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	client := &http.Client{
		Transport:     &http.Transport{Proxy: nil, DisableKeepAlives: true},
		Timeout:       5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	return resp.StatusCode == http.StatusNoContent
}
