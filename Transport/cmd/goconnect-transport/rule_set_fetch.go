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

// Keep these exact, public list URLs in sync with DomesticRuleSet.source.
// Neither other GitHub paths nor custom hosts may dial a reserved address.
const (
	domesticRulesHost = "raw.githubusercontent.com"
	domesticRulesBase = "https://" + domesticRulesHost + "/MetaCubeX/meta-rules-dat/meta/geo/"
)

func ruleSetDialControl(source string, bind func(netip.Addr, syscall.RawConn) error) func(context.Context, string, string, syscall.RawConn) error {
	switch source {
	case domesticRulesBase + "geosite/cn.list", domesticRulesBase + "geoip/cn.list":
		return func(ctx context.Context, network, address string, conn syscall.RawConn) error {
			ap, err := netip.ParseAddrPort(address)
			if err == nil && network == "tcp4" && ap.Port() == 443 && ruleSetMappingAddress(ap.Addr()) {
				return bind(ap.Addr(), conn)
			}
			return checkRuleSetDial(ctx, network, address, conn)
		}
	default:
		return checkRuleSetDial
	}
}

// Mihomo allocates from network+4 through the address before broadcast.
// The reserved TUN range and addresses outside these pools stay blocked.
func ruleSetMappingAddress(ip netip.Addr) bool {
	for _, pool := range managedDNSPools {
		if pool.Contains(ip) {
			first := pool.Addr().Next().Next().Next() // pool.Addr() is the gateway
			return !ip.Less(first) && pool.Contains(ip.Next())
		}
	}
	return false
}

// A reserved address alone is never evidence of FakeIP. Recheck the current
// managed resolver's exact mapping and pin this socket to the verified tunnel
// so a stale DNS entry cannot fall through to a physical network.
func bindRuleSetMapping(ip netip.Addr, conn syscall.RawConn) error {
	data, err := systemCommand("/usr/sbin/scutil", "--dns")
	if err != nil {
		return errInvalidRuleSet
	}
	resolvers, err := parseNativeResolvers(string(data))
	if err != nil {
		return errInvalidRuleSet
	}
	resolver, err := (managedDNSPlan{resolvers: resolvers}).defaultResolver()
	if err != nil || !matchesRuleSetMapping(resolver, ip) {
		return errInvalidRuleSet
	}
	device, err := routeInterface(ip.String())
	if err != nil || !safeTunInterface.MatchString(device) || !strings.HasPrefix(device, "utun") {
		return errInvalidRuleSet
	}
	iface, err := net.InterfaceByName(device)
	if err != nil || iface.Index <= 0 || iface.Flags&net.FlagUp == 0 || verifyManagedTunAddresses(iface.Addrs()) != nil {
		return errInvalidRuleSet
	}
	return bindSocketToInterface(conn, iface.Index, false)
}

func matchesRuleSetMapping(resolver nativeResolver, ip netip.Addr) bool {
	if !ip.Is4() || len(resolver.servers) != 1 || resolver.servers[0] != netip.MustParseAddr("127.0.0.1") ||
		resolver.port < 1024 || resolver.port > 65535 {
		return false
	}
	port := uint16(resolver.port)
	return managedDNSReady(port) == nil && verifyManagedDNSAnswer(port, domesticRulesHost+".", ip.As4()) == nil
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
	dialer := net.Dialer{Timeout: 10 * time.Second, ControlContext: ruleSetDialControl(input.URL, bindRuleSetMapping)}
	data, err = fetchRuleSet(ctx, input.URL, &http.Transport{DialContext: dialer.DialContext, TLSHandshakeTimeout: 10 * time.Second, MaxResponseHeaderBytes: 65536, DisableKeepAlives: true})
	if err != nil {
		return err
	}
	_, err = os.Stdout.Write(data)
	return err
}
