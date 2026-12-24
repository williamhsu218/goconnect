package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func manifestOf(data []byte) *ruleSetManifest {
	return &ruleSetManifest{Bytes: len(data), Entries: bytes.Count(data, []byte{'\n'}), SHA256: fmt.Sprintf("%x", sha256.Sum256(data))}
}

func fixtureRules(t *testing.T, text string) *directRuleSet {
	t.Helper()
	data := []byte(text)
	rules, err := manifestOf(data).parse(data)
	if err != nil {
		t.Fatal(err)
	}
	return rules
}

func TestDirectRuleSetLockedFormatAndCount(t *testing.T) {
	valid := "+.cn\n+.xn--fiqs8s\n+.sub.example\n=host.example\n10.0.0.0/8\n2001:db8::/32\n+.sub.example\n"
	rules := fixtureRules(t, valid)
	if len(rules.domains) != 4 || len(rules.networks) != 2 {
		t.Fatal("overlap not deduplicated")
	}
	for _, line := range []string{"", "+.*", "+.a", "+.123", "=cn", "=1.2.3.4", "=host.example,DIRECT", "+.bad-.example", "MATCH,DIRECT", ".example", "http://example.com", "payload:", "127.0.0.1/32", "0.0.0.0/0", "::/0", "198.51.100.23/16", "10.0.0.1", "::ffff:10.2.3.4/128", "=X.example", "=a.test\r", "=a.test\x00"} {
		bad := []byte(valid + line + "\n")
		if _, err := manifestOf(bad).parse(bad); err == nil {
			t.Fatal("accepted", line)
		}
	}
	data := []byte(valid)
	for _, change := range []func(*ruleSetManifest){
		func(m *ruleSetManifest) { m.Bytes++ }, func(m *ruleSetManifest) { m.Entries-- }, func(m *ruleSetManifest) { m.SHA256 = strings.Repeat("0", 64) },
		func(m *ruleSetManifest) { m.Entries = maxRuleSetEntries + 1 }, func(m *ruleSetManifest) { m.Bytes = maxRuleSetBytes + 1 },
	} {
		m := manifestOf(data)
		change(m)
		if _, err := m.parse(data); err == nil {
			t.Fatal("accepted inconsistent manifest")
		}
	}
	m := manifestOf(data)
	for _, req := range []routeRequest{{RuleSet: m}, {RuleSet: m, CompanyShared: true}, {RuleSet: m, TransparentRouting: true, LiveRouting: true, ProbeOnly: true}} {
		if !errors.Is(req.validate(), errInvalidRuleSet) {
			t.Fatal("accepted outside a transparent session")
		}
	}
}

func TestDirectRulesLargeFileCannotRaiseSessionLimitOrFollowLinks(t *testing.T) {
	root := t.TempDir()
	dir, err := os.Open(root)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	data := bytes.Repeat([]byte("+.service.example\n"), 5500)
	path := filepath.Join(root, "direct-rules.txt")
	uid := uint32(os.Getuid())
	if err = os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, err = readOwned(dir, "direct-rules.txt", uid); err == nil {
		t.Fatal("raised the control file limit")
	}
	if got, _, err := readOwnedBounded(dir, "direct-rules.txt", uid, int64(len(data))); err != nil || !bytes.Equal(got, data) {
		t.Fatal(err)
	}
	if err = os.Symlink(path, filepath.Join(root, "link")); err != nil {
		t.Fatal(err)
	}
	if _, _, err = readOwnedBounded(dir, "link", uid, maxRuleSetBytes); err == nil {
		t.Fatal("followed a symlink")
	}
	if _, _, err = readOwnedBounded(dir, "direct-rules.txt", uid+1, maxRuleSetBytes); err == nil {
		t.Fatal("wrong owner")
	}
	if err = os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, _, err = readOwnedBounded(dir, "direct-rules.txt", uid, maxRuleSetBytes); err == nil {
		t.Fatal("public file")
	}
	if err = os.Chmod(path, 0600); err != nil {
		t.Fatal(err)
	}
	if err = os.Link(path, filepath.Join(root, "hardlink")); err != nil {
		t.Fatal(err)
	}
	if _, _, err = readOwnedBounded(dir, "direct-rules.txt", uid, maxRuleSetBytes); err == nil {
		t.Fatal("multi-link file")
	}
}

func TestMappingPoolAvoidsSharedCIDRs(t *testing.T) {
	r := fakeIPConflictRequest()
	r.ruleSet = fixtureRules(t, "198.18.1.0/24\n198.19.100.0/24\n")
	err := withValidatedTransparentAddresses(r, transparentAddressSpace{}, func() ([]netip.Prefix, error) { return nil, nil }, func() ([]netip.Prefix, error) { return nil, nil }, func(selected routeRequest) error {
		if selected.fakeIPPool != managedDNSPools[2] {
			t.Fatal("shared CIDR was ignored", selected.fakeIPPool)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestLiveDirectRuleSetDNSAndRouting(t *testing.T) {
	for _, mode := range []string{modeWhitelist, modeGlobal} {
		for _, perApp := range []bool{false, true} {
			if perApp && mode == modeWhitelist {
				continue
			}
			t.Run(fmt.Sprintf("%s/per-app-%v", mode, perApp), func(t *testing.T) {
				set := fixtureRules(t, "+.cn\n=single.example\n+.direct.example\n198.51.100.0/24\n2001:db8::/32\n")
				r := routeRequest{ruleSet: set, DirectAppDNS: perApp}
				f := newAddressPolicyCore(t, mode, r, nil, "192.0.2.40", "203.0.113.42")
				for _, name := range []string{"a.test.cn", "single.example", "direct.example", "a.b.direct.example"} {
					if got := f.query(t, name); got != "192.0.2.40" {
						t.Fatalf("direct DNS %s -> %s", name, got)
					}
					if body, err := f.request(f.listed, name); err != nil || body != "OriginalNetwork" {
						t.Fatal("direct domain", name, body, err)
					}
				}
				if f.proxied.queries.Load() != 0 {
					t.Fatal("direct domain escaped to protected resolver")
				}
				for _, name := range []string{"198.51.100.9", "2001:db8::12"} {
					if body, err := f.request(f.listed, name); err != nil || body != "OriginalNetwork" {
						t.Fatal("CIDR", name, body, err)
					}
				}
				for _, name := range []string{"sub.single.example", "notdirect.example", "elsewhere.example"} {
					address := f.query(t, name)
					if body, err := f.request(f.listed, address); err != nil || body != "GoConnect" {
						t.Fatal("unexpected direct", name, address, body, err)
					}
				}
			})
		}
	}
}

// A real, user-mode core must see records at both ends of a list well
// beyond the message limit, on the first request immediately after startup.
func TestLiveLargeDirectRuleSet(t *testing.T) {
	if os.Getenv("GOCONNECT_TEST_RUNTIME") == "" {
		t.Skip("packaged runtime required")
	}
	var data strings.Builder
	for i := 0; i < 110177; i++ {
		fmt.Fprintf(&data, "+.d%d.example\n", i)
	}
	data.WriteString("=exact.example\n198.51.100.0/24\n2001:db8::/32\n")
	r := routeRequest{ruleSet: fixtureRules(t, data.String())}
	f := newAddressPolicyCore(t, modeWhitelist, r, nil, "192.0.2.40", "203.0.113.42")
	for _, host := range []string{"d0.example", "a.d55000.example", "d110176.example", "exact.example"} {
		if answer := f.query(t, host); answer != "192.0.2.40" {
			t.Fatalf("wrong resolver for %s: %s", host, answer)
		}
		if body, err := f.request(f.listed, host); err != nil || body != "OriginalNetwork" {
			t.Fatal("large set missed", host, body, err)
		}
	}
	for _, ip := range []string{"198.51.100.20", "2001:db8::ad"} {
		if body, err := f.request(f.listed, ip); err != nil || body != "OriginalNetwork" {
			t.Fatal("missed IP in large set", ip, body, err)
		}
	}
	for _, host := range []string{"d110177.example", "other.exact.example"} {
		addr := f.query(t, host)
		if body, err := f.request(f.listed, addr); err != nil || body != "GoConnect" {
			t.Fatal("non-match went direct", host, addr, body, err)
		}
	}
}

func TestLiveDirectRuleSetDeferredAddressAndCompanyProtection(t *testing.T) {
	r := routeRequest{ruleSet: fixtureRules(t, "198.51.100.0/24\n10.201.0.0/16\n")}
	f := newAddressPolicyCore(t, modeWhitelist, r, nil, "192.0.2.41", "198.51.100.42")
	addr := f.query(t, "public.policy.example")
	if f.native.queries.Load() != 0 || f.proxied.queries.Load() != 0 {
		t.Fatal("resolved before process attribution")
	}
	if body, err := f.request(f.listed, addr); err != nil || body != "OriginalNetwork" {
		t.Fatal("rematch", body, err)
	}
	if f.native.queries.Load() != 0 || f.proxied.queries.Load() == 0 {
		t.Fatal("wrong resolver for rematch")
	}
	gate, _, _ := fixtureCompanyGate(t)
	r.Company = &gate.reservation
	g := newAddressPolicyCore(t, modeWhitelist, r, nil, "10.201.0.9", "10.201.0.9", addressPolicyOptions{configure: gate.configure})
	addr = g.query(t, "alias.public.example")
	if body, err := g.request(g.listed, addr); err == nil || body != "" {
		t.Fatal("shared rule bypassed company protection", err)
	}
}

type ruleSourceTransport func(*http.Request) (*http.Response, error)

func (t ruleSourceTransport) RoundTrip(r *http.Request) (*http.Response, error) { return t(r) }

func TestRuleSetFetchBoundaries(t *testing.T) {
	const source = "https://rules.example/cn.list"
	for _, invalid := range []string{"http://rules.example/r", "https://localhost/a", "https://x.local/a", "https://192.168.1.1/a", "https://[::1]/a", "https://a:b@rules.example/file", source + "?token=x", source + "#x", "https://rules.example:8443/a"} {
		if publicRuleSetURL(invalid) {
			t.Fatal("invalid URL accepted")
		}
	}
	for _, bad := range []string{"127.0.0.1:443", "0.0.0.1:443", "[::ffff:10.2.3.4]:443", "192.168.40.2:443", "100.64.0.1:443", "198.18.0.4:443", "169.254.169.254:443", "[fc00::1]:443", "[fe80::1]:443", "[::1]:443", "8.8.8.8:80"} {
		if checkRuleSetDial(context.Background(), "tcp", bad, nil) == nil {
			t.Fatal("invalid dial accepted", bad)
		}
	}
	if checkRuleSetDial(context.Background(), "tcp", "8.8.8.8:443", nil) != nil {
		t.Fatal("valid public dial refused")
	}
	for _, status := range []int{200, 302, 403, 503} {
		called := 0
		data, err := fetchRuleSet(context.Background(), source, ruleSourceTransport(func(r *http.Request) (*http.Response, error) {
			called++
			if r.URL.String() != source || r.Header.Get("Cookie") != "" || r.Header.Get("Authorization") != "" {
				t.Fatal("credentials or redirect")
			}
			return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader("+.cn")), Header: http.Header{"Location": {"https://other.example/list"}}}, nil
		}))
		if called != 1 || (err == nil) != (status == 200) || (status == 200 && string(data) != "+.cn") {
			t.Fatal("unexpected fetch", called, status, err)
		}
	}
	if _, err := fetchRuleSet(context.Background(), source, ruleSourceTransport(func(*http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, ContentLength: -1, Body: io.NopCloser(strings.NewReader(strings.Repeat("x", maxRuleSetBytes+1)))}, nil
	})); err == nil {
		t.Fatal("unbounded body")
	}
}
