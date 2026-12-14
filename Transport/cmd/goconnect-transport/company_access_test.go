package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
)

func companyAccessFixture() (routeRequest, originalNetwork, []localNetworkRoute, netip.Prefix) {
	addr := netip.MustParsePrefix("192.168.31.12/24")
	original := originalNetwork{Interface: "en7", Gateway: "192.168.31.1"}
	local := []localNetworkRoute{{Interface: "en7", Prefix: addr.Masked()}}
	r := routeRequest{TransparentRouting: true, LiveRouting: true, RoutingMode: modeGlobal, Gateway: "198.51.100.9",
		Company:       &companyReservation{AccessMode: companyVPN, Networks: []string{"10.201.0.0/16", "192.168.31.95/32"}, Domains: []string{"corp.example.invalid"}, GatewayHost: "vpn.example.invalid", GatewayPort: 443},
		DirectDomains: []domainRule{{Domain: "10.201.0.9"}, {Domain: "corp.example.invalid"}, {Domain: "git.corp.example.invalid"}, {Domain: "sub.corp.example.invalid", IncludeSubdomains: true}, {Domain: "other.example.invalid"}},
		managedDNS:    &managedDNSPlan{port: 5454, resolvers: []nativeResolver{{servers: []netip.Addr{netip.MustParseAddr("192.0.2.53")}, port: 53, searchDomains: []string{"sub.corp.example.invalid"}}}}}
	return r, original, local, addr
}

func TestCompanyAccessRulesAndDNSShareOneScope(t *testing.T) {
	r, o, lan, addr := companyAccessFixture()
	initial := slices.Clone(r.DirectDomains)
	c := transparentConnection{original: o, local: lan, device: "utun999", port: 12345}
	g := &companyGate{reservation: *r.Company, dnsPort: 5025}
	for _, mode := range []string{companyDirect, companyVPN, companyOff, companyDirect} {
		r.Company.AccessMode = mode
		r.Company.LocalApprovals = nil
		if mode == companyVPN {
			r.Company.LocalApprovals = []companyLocalApproval{{r.Company.Networks[1], o.Interface, addr.String()}}
		}
		plan, err := planCompanyAccess(r, o, lan, tailscaleBypass{}, []netip.Prefix{addr})
		if err != nil {
			t.Fatal(err)
		}
		cfg := c.companyConfig(plan, g)
		rules := strings.Join(cfg["rules"].([]string), "\n")
		policy := cfg["dns"].(map[string]any)["nameserver-policy"].(map[string]any)
		const suffix = "+.corp.example.invalid"
		switch mode {
		case companyVPN:
			if !slices.Equal(plan.vpn, []string{"10.201.0.0/16"}) || plan.suppressed != 4 || len(plan.request.DirectDomains) != 1 {
				t.Fatalf("incorrect VPN scope %+v", plan)
			}
			if !strings.Contains(rules, "10.201.0.0/16,CompanyGate") || strings.Contains(rules, "192.168.31.95/32,CompanyGate") || strings.Contains(rules, "git.corp.example.invalid") {
				t.Fatal(rules)
			}
			if fmt.Sprint(policy[suffix]) != "[tcp://127.0.0.1:5025]" || policy["other.example.invalid"] == nil {
				t.Fatal(policy)
			}
			for _, k := range []string{"corp.example.invalid", "git.corp.example.invalid", "+.sub.corp.example.invalid"} {
				if policy[k] != nil {
					t.Fatalf("stale native policy %s", k)
				}
			}
		case companyOff:
			if !slices.Equal(plan.request.DirectDomains, initial) || plan.request.Company != nil || policy[suffix] != nil || policy["git.corp.example.invalid"] == nil {
				t.Fatal("off did not restore original policy")
			}
		case companyDirect:
			if plan.request.Company != nil || strings.Contains(rules, "CompanyGate") || !strings.Contains(rules, "10.201.0.0/16,OriginalNetwork") || !strings.Contains(rules, "DOMAIN-SUFFIX,corp.example.invalid,OriginalNetwork") || !strings.Contains(fmt.Sprint(policy[suffix]), "192.0.2.53") {
				t.Fatalf("%s %v", rules, policy)
			}
		}
		if !slices.Equal(r.DirectDomains, initial) {
			t.Fatal("session edit persisted")
		}
	}
}
func TestCompanyAccessRejectsAmbiguousBypasses(t *testing.T) {
	r, o, lan, addr := companyAccessFixture()
	approval := companyLocalApproval{r.Company.Networks[1], o.Interface, addr.String()}
	check := func(label string, ok bool) {
		t.Helper()
		_, err := planCompanyAccess(r, o, lan, tailscaleBypass{}, []netip.Prefix{addr})
		if (err == nil) != ok {
			t.Fatalf("%s: %v", label, err)
		}
	}
	check("no local consent", false)
	r.Company.LocalApprovals = []companyLocalApproval{approval}
	check("approved", true)
	for _, entry := range []companyLocalApproval{{approval.Network, "en2", approval.Address}, {approval.Network, "en7", "192.168.31.11/24"}, {"192.168.31.98/32", "en7", approval.Address}} {
		r.Company.LocalApprovals = []companyLocalApproval{entry}
		check("stale or unrelated", false)
	}
	r.Company.LocalApprovals = []companyLocalApproval{approval, approval}
	check("duplicate", false)
	r.Company.LocalApprovals = []companyLocalApproval{approval}
	other := tailscaleBypass{Prefixes: []netip.Prefix{addr.Masked()}}
	if _, err := planCompanyAccess(r, o, lan, other, []netip.Prefix{addr}); err == nil {
		t.Fatal("bypassed Tailscale")
	}
	lan = append(lan, localNetworkRoute{"en8", addr.Masked()})
	check("multiple interfaces", false)
	lan = lan[:1]
	for _, rule := range []domainRule{{Domain: "10.0.0.0/8"}, {Domain: "example.invalid", IncludeSubdomains: true}} {
		r.DirectDomains = []domainRule{rule}
		check("broader direct rule", false)
	}
	r.DirectDomains = nil
	r.Company.Networks = r.Company.Networks[1:]
	check("all local", false)
	r.Company.Networks = []string{"10.201.0.0/16", "192.168.30.0/23"}
	r.Company.LocalApprovals[0].Network = r.Company.Networks[1]
	check("partial overlap", false)
	r.Company.LocalApprovals = nil
	r.Company.Networks = r.Company.Networks[:1]
	check("home VPN", true)
	r.Company.GatewayHost = ""
	r.Company.GatewayPort = 0
	check("missing gateway", false)
	r.Company.AccessMode = companyDirect
	check("direct without gateway", true)
}
func TestCompanyAccessRequiresFreshAcknowledgedChange(t *testing.T) {
	g, claim, _ := fixtureCompanyGate(t)
	g.publishAccess(companyAccessPlan{mode: companyVPN, vpn: g.reservation.Networks})
	calls := 0
	g.changeAccess = func(cmd companyCommand) (companyAccessPlan, error) {
		calls++
		if calls == 1 {
			return companyAccessPlan{}, errors.New("internal detail")
		}
		return companyAccessPlan{mode: cmd.AccessMode}, nil
	}
	activateCompanyGate(t, g, claim, companyTestGeneration)
	cmd := companyCommand{ExpectedRevision: g.snapshot().Revision, Action: "access", Generation: "00000000-0000-4000-8000-000000000002", AccessMode: companyDirect}
	g.switchAccess(cmd)
	if err := g.command(context.Background(), companyCommand{Action: "block", Generation: companyTestGeneration, ExpectedRevision: g.snapshot().Revision}); err != nil {
		t.Fatal(err)
	}
	g.switchAccess(cmd)
	if calls != 0 {
		t.Fatal("accepted active or stale switch")
	}
	cmd.ExpectedRevision = g.snapshot().Revision
	g.switchAccess(cmd)
	if s := g.snapshot(); s.AccessRequest != cmd.Generation || s.AccessMode != companyVPN || s.AccessError == "" || strings.Contains(s.AccessError, "internal detail") {
		t.Fatal(s)
	}
	cmd.ExpectedRevision = g.snapshot().Revision
	g.switchAccess(cmd)
	if calls != 1 {
		t.Fatal("replayed switch")
	}
	cmd.Generation = "00000000-0000-4000-8000-000000000003"
	g.switchAccess(cmd)
	if s := g.snapshot(); s.AccessMode != companyDirect || s.State != "direct" || s.AccessError != "" {
		t.Fatal(s)
	}
	if g.command(context.Background(), companyCommand{ExpectedRevision: g.snapshot().Revision, Action: "prepare", Generation: companyTestGeneration, Backend: &claim}) == nil {
		t.Fatal("attached company outside VPN")
	}
}

// Fail after applying a new plan and ensure rollback does not use the client
// request or depend on a real controller, network service or system DNS.
func TestCompanyAccessRollbackAfterDNSFailure(t *testing.T) {
	r, o, _, _ := companyAccessFixture()
	r.Token = "isolated-authorization"
	g := &companyGate{reservation: *r.Company, dnsPort: 5085, port: 6012}
	file := filepath.Join(t.TempDir(), "config.json")
	var applied, deleted atomic.Int32
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		if q.Header.Get("Authorization") != "Bearer "+r.Token {
			t.Error("missing controller auth")
		}
		switch q.Method + " " + q.URL.RequestURI() {
		case "PUT /configs":
			var body map[string]string
			if json.NewDecoder(q.Body).Decode(&body) != nil || len(body) != 1 || body["path"] != file {
				t.Error("untrusted controller reload")
			}
			var cfg struct{ Rules []string }
			data, err := os.ReadFile(file)
			if err != nil || json.Unmarshal(data, &cfg) != nil {
				t.Error("missing private config")
			}
			rules := strings.Join(cfg.Rules, "\n")
			if (applied.Add(1) == 2) != strings.Contains(rules, "CompanyGate") {
				t.Error("unexpected policy")
			}
			w.WriteHeader(204)
		case "GET /connections":
			fmt.Fprint(w, "{\"connections\":[{\"id\":\""+companyTestGeneration+"\",\"metadata\":{\"host\":\"Git.Corp.Example.Invalid.\"}},{\"id\":\"00000000-0000-4000-8000-000000000010\",\"metadata\":{\"host\":\"notcorp.example.invalid\"}}]}")
		case "DELETE /connections/" + companyTestGeneration:
			deleted.Add(1)
			w.WriteHeader(204)
		default:
			t.Errorf("unexpected mutation: %s %s", q.Method, q.URL.RequestURI())
			w.WriteHeader(400)
		}
	}))
	defer api.Close()
	c := transparentConnection{port: uint16(api.Listener.Addr().(*net.TCPAddr).Port), original: o, device: "utun999"}
	c.ops.network = func(dev string) (originalNetwork, error) {
		if dev != c.device {
			t.Fatal("forgot active TUN")
		}
		return o, nil
	}
	var probes int
	c.ops.checkDNS = func(port uint16) error {
		probes++
		if probes == 1 {
			return errors.New("injected DNS failure")
		}
		return nil
	}
	original, err := c.companyPlanFor(r)
	if err != nil {
		t.Fatal(err)
	}
	g.publishAccess(original)
	g.changeAccess = c.accessSwitcher(context.Background(), r, g, file, func() error { return nil })
	g.switchAccess(companyCommand{Action: "access", Generation: companyTestGeneration, AccessMode: companyDirect})
	s := g.snapshot()
	if probes != 2 || applied.Load() != 2 || deleted.Load() != 2 || g.accessFatal != nil || s.AccessMode != companyVPN || s.State != "blocked" || s.AccessError == "" || s.AccessRequest != companyTestGeneration {
		t.Fatalf("incomplete rollback: applied %d deleted %d state %+v fatal %v", applied.Load(), deleted.Load(), s, g.accessFatal)
	}
	if info, err := os.Stat(file); err != nil || info.Mode().Perm() != 0600 {
		t.Fatal("wrong config permissions")
	}
	c.ops.network = func(string) (originalNetwork, error) { return originalNetwork{Interface: "en8"}, nil }
	g.switchAccess(companyCommand{Action: "access", Generation: "00000000-0000-4000-8000-000000000012", ExpectedRevision: s.Revision, AccessMode: companyOff})
	if applied.Load() != 2 || g.snapshot().AccessMode != companyVPN {
		t.Fatal("changed network accepted")
	}
}

func TestCompanyAccessLocalExceptionKeepsVPNCoverageStrict(t *testing.T) {
	r, o, lan, addr := companyAccessFixture()
	r.Company.LocalApprovals = []companyLocalApproval{{r.Company.Networks[1], o.Interface, addr.String()}}
	plan, err := planCompanyAccess(r, o, lan, tailscaleBypass{}, []netip.Prefix{addr})
	if err != nil {
		t.Fatal(err)
	}
	g, claim, _ := fixtureCompanyGate(t)
	g.reservation = *r.Company
	g.publishAccess(plan)
	claim.RemoteExcluded = []string{r.Company.Networks[1]}
	activateCompanyGate(t, g, claim, companyTestGeneration)
	if _, ok := localCompanyAddress(g.active.local, netip.MustParseAddr("192.168.31.95")); !ok {
		t.Error("missing approved target")
	}
	if _, ok := localCompanyAddress(g.active.local, netip.MustParseAddr("192.168.31.94")); ok {
		t.Error("adjacent target became local")
	}
	if _, ok := localCompanyAddress(g.active.local, netip.MustParseAddr("10.201.0.9")); ok {
		t.Error("remaining VPN target became local")
	}
	if g.localApprovalsIntact("lo0") {
		t.Fatal("approval survived new interface")
	}
	if err := g.command(context.Background(), companyCommand{Action: "block", ExpectedRevision: g.snapshot().Revision, Generation: companyTestGeneration}); err != nil {
		t.Fatal(err)
	}
	claim.RemoteNetworks = []string{"10.201.0.0/24"}
	if g.command(context.Background(), companyCommand{Action: "prepare", Backend: &claim, ExpectedRevision: g.snapshot().Revision, Generation: "00000000-0000-4000-8000-000000000003"}) == nil {
		t.Fatal("server accepted with incomplete VPN coverage")
	}
}
