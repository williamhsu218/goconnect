package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strings"
	"syscall"
	"time"
)

// Plain public HTTPS lists only. A subscription URL (especially a URL with
// an account or token in its query) is not a rule source.
func publicRuleSetURL(raw string) bool {
	if len(raw) > 2048 || strings.ContainsAny(raw, "?#\\\t\r\n ") {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Opaque != "" || u.Host != u.Hostname() || u.Path == "" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	return validDirectDomain(host) && !strings.HasSuffix(host, ".local") && !strings.HasSuffix(host, ".localhost")
}

// Check the actual target chosen by the dialer, including DNS retries, instead
// of validating an independent lookup and then resolving the name again.
func checkRuleSetDial(_ context.Context, _, address string, _ syscall.RawConn) error {
	ap, err := netip.ParseAddrPort(address)
	if err != nil || ap.Port() != 443 {
		return errInvalidRuleSet
	}
	ip := ap.Addr().Unmap()
	if _, err = publicIPValue(ip.String()); err != nil {
		return errInvalidRuleSet
	}
	if ip.Is4() && ip.As4()[0] == 0 || ip.Is6() && !netip.MustParsePrefix("2000::/3").Contains(ip) {
		return errInvalidRuleSet
	}
	return nil
}

func fetchRuleSet(ctx context.Context, raw string, transport http.RoundTripper) ([]byte, error) {
	if !publicRuleSetURL(raw) {
		return nil, errInvalidRuleSet
	}
	client := &http.Client{Transport: transport, Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	defer client.CloseIdleConnections()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, raw, nil)
	if err != nil {
		return nil, errInvalidRuleSet
	}
	req.Header.Set("Accept", "text/plain, application/yaml, application/octet-stream")
	response, err := client.Do(req)
	if err != nil {
		return nil, errInvalidRuleSet
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK || response.ContentLength > maxRuleSetBytes {
		return nil, errInvalidRuleSet
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, maxRuleSetBytes+1))
	if err != nil || len(data) == 0 || len(data) > maxRuleSetBytes {
		return nil, errInvalidRuleSet
	}
	return data, nil
}

func ruleSetFetchCommand(ctx context.Context) error {
	if os.Geteuid() == 0 || len(os.Args) != 2 {
		return errors.New("user session required")
	}
	var input struct {
		URL string `json:"url"`
	}
	data, err := io.ReadAll(io.LimitReader(os.Stdin, 4097))
	if err != nil || len(data) > 4096 || json.Unmarshal(data, &input) != nil {
		return errInvalidRuleSet
	}
	dialer := net.Dialer{Timeout: 10 * time.Second, ControlContext: checkRuleSetDial}
	data, err = fetchRuleSet(ctx, input.URL, &http.Transport{DialContext: dialer.DialContext, TLSHandshakeTimeout: 10 * time.Second, MaxResponseHeaderBytes: 65536, DisableKeepAlives: true})
	if err != nil {
		return err
	}
	_, err = os.Stdout.Write(data)
	return err
}
