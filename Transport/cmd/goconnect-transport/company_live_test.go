package main

import (
	"context"
	"encoding/json"
	"fmt"
	"goconnect.local/transport/internal/bridge"
	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/net/proxy"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

type companyPrimaryFixture struct{ companyFixtureDialer }

func (d *companyPrimaryFixture) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	return d.companyFixtureDialer.DialContext(ctx, network, "10.201.0.9:443")
}

// Real Mihomo forwarding with TUN/SCDynamicStore explicitly absent. Real system
// ingress, resolver selection and SMB remain separate live acceptance gates.
func TestLiveCompanyGateStableCore(t *testing.T) {
	runtime := os.Getenv("GOCONNECT_TEST_RUNTIME")
	if runtime == "" {
		t.Skip("set packaged runtime for isolated real-core acceptance")
	}
	gate, claim, companyFixture := fixtureCompanyGate(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	primaryListener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer primaryListener.Close()
	token := strings.Repeat("p", 64)
	go func() {
		_ = (&bridge.SOCKSServer{Token: token, Dialer: &companyPrimaryFixture{}}).Serve(ctx, primaryListener)
	}()
	controller, _ := freePort()
	socks, _ := freePort()
	dnsPort, _ := freePort()
	request := routeRequest{RoutingMode: modeGlobal, Token: token, SOCKSPort: uint16(primaryListener.Addr().(*net.TCPAddr).Port), managedDNS: &managedDNSPlan{port: dnsPort, resolvers: []nativeResolver{{servers: []netip.Addr{netip.MustParseAddr("127.0.0.1")}, port: 53}}}}
	config := makeTransparentConfig(request, "utun999", controller, originalNetwork{Interface: "lo0"}, nil, tailscaleBypass{})
	config["tun"].(map[string]any)["enable"] = false
	config["socks-port"] = socks
	config["log-level"] = "warning"
	gate.configure(config)
	directory := t.TempDir()
	data, _ := json.Marshal(config)
	configPath := filepath.Join(directory, "config.json")
	if err = os.WriteFile(configPath, data, 0600); err != nil {
		t.Fatal(err)
	}
	core := exec.Command(filepath.Join(runtime, "bin/mihomo"), "-d", directory, "-f", configPath)
	core.Env = managedTunEnvironment()
	log, err := os.Create(filepath.Join(directory, "core.log"))
	if err != nil {
		t.Fatal(err)
	}
	defer log.Close()
	core.Stdout = log
	core.Stderr = log
	if err = core.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { core.Process.Kill(); core.Wait() }()
	address := net.JoinHostPort("127.0.0.1", strconv.Itoa(int(socks)))
	var primary net.Conn
	front, _ := proxy.SOCKS5("tcp", address, nil, nil)
	for i := 0; i < 50; i++ {
		primary, err = front.Dial("tcp", "198.51.100.9:443")
		if err == nil {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if err != nil {
		logs, _ := os.ReadFile(filepath.Join(directory, "core.log"))
		t.Fatalf("core startup: %v %s", err, logs)
	}
	defer primary.Close()
	primary.SetDeadline(time.Now().Add(4 * time.Second))
	initial := "GET / HTTP/1.1\r\nHost: primary.example.invalid\r\n\r\n"
	io.WriteString(primary, initial)
	initialReply := make([]byte, len(initial))
	if _, err = io.ReadFull(primary, initialReply); err != nil || string(initialReply) != initial {
		t.Fatalf("primary fixture: %v", err)
	}
	echoCompany(t, primary)
	for i := 0; i < 3; i++ {
		gen := companyTestGeneration[:35] + string(rune('1'+i))
		activateCompanyGate(t, gate, claim, gen)
		beforeBusiness := companyFixture.business.Load()
		company, err := front.Dial("tcp", "app.corp.example.invalid:443")
		if err != nil {
			t.Fatal(err)
		}
		echoCompany(t, company)
		if companyFixture.business.Load() != beforeBusiness+1 {
			t.Fatal("company business bypassed CompanyGate")
		}
		echoCompany(t, primary)
		if err = gate.command(context.Background(), companyCommand{ExpectedRevision: gate.snapshot().Revision, Generation: gen, Action: "block"}); err != nil {
			t.Fatal(err)
		}
		company.Close()
		echoCompany(t, primary)
		if core.ProcessState != nil {
			t.Fatal("primary core restarted or exited")
		}
	}
	activateCompanyGate(t, gate, claim, "00000000-0000-4000-8000-000000000009")
	beforeBusiness := companyFixture.business.Load()
	company, err := front.Dial("tcp", "10.201.0.9:443")
	if err != nil {
		t.Fatal(err)
	}
	defer company.Close()
	company.SetDeadline(time.Now().Add(3 * time.Second))
	payload := "GET / HTTP/1.1\r\nHost: outside.example.invalid\r\n\r\n"
	if _, err = io.WriteString(company, payload); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, len(payload))
	if _, err = io.ReadFull(company, reply); err != nil || string(reply) != payload {
		t.Fatalf("company literal sniffer changed target: %v", err)
	}
	if companyFixture.business.Load() != beforeBusiness+1 {
		t.Fatal("company literal leaked into primary")
	}
	if err = gate.command(ctx, companyCommand{ExpectedRevision: gate.snapshot().Revision, Generation: gate.snapshot().Generation, Action: "block"}); err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{modeGlobal, modeWhitelist} {
		t.Run("CompanyAccess/"+mode, func(t *testing.T) {
			worker := companyCore{&http.Client{Timeout: 2 * time.Second}, controller, token, configPath, &gate.reservation}
			request.RoutingMode = mode
			exerciseCompanyAccess(t, worker, gate, claim, request, front, primary, socks)
		})
	}
}

// The bundled core must return an actual company address for a reserved name
// that would otherwise enter the public fake-IP pool.
func TestLiveCompanyDNSRealRecordsInWhitelist(t *testing.T) {
	if os.Getenv("GOCONNECT_TEST_RUNTIME") == "" {
		t.Skip("packaged runtime required")
	}
	scope := fmt.Sprintf("qa-%d.goconnect-company.invalid", time.Now().UnixNano())
	gate, claim, backend := fixtureCompanyGateWithDomain(t, scope)
	activateCompanyGate(t, gate, claim, companyTestGeneration)

	port, err := freePort()
	if err != nil {
		t.Fatal(err)
	}
	api, err := freePort()
	if err != nil {
		t.Fatal(err)
	}
	request := routeRequest{
		RoutingMode: modeWhitelist, Token: gate.token, SOCKSPort: gate.port, Company: &gate.reservation,
		managedDNS: &managedDNSPlan{port: port, resolvers: []nativeResolver{{servers: []netip.Addr{netip.MustParseAddr("127.0.0.1")}, port: 53}}},
	}
	config := makeTransparentConfig(request, "utun999", api, originalNetwork{Interface: "lo0"}, nil, tailscaleBypass{})
	gate.configure(config)
	startManagedDNSCore(t, config, port)
	want := [4]byte{10, 201, 0, 9}
	for _, network := range []string{"udp", "tcp"} {
		reply, err := queryManagedDNS(port, network+"."+scope, network)
		if err != nil || reply.RCode != dnsmessage.RCodeSuccess || len(reply.Answers) != 1 {
			t.Fatalf("company DNS through the packaged core (%s): %v, %v", network, reply.RCode, err)
		}
		a, ok := reply.Answers[0].Body.(*dnsmessage.AResource)
		if !ok || a.A != want {
			t.Fatalf("company hostname did not get its approved real address: %v", reply.Answers)
		}
	}
	before := backend.dns.Load()
	unrelated, err := queryManagedDNS(port, "unrelated.goconnect-test.invalid", "udp")
	if err != nil || len(unrelated.Answers) != 1 {
		t.Fatalf("unrelated name did not retain its fake-IP mapping: %v", err)
	}
	a, ok := unrelated.Answers[0].Body.(*dnsmessage.AResource)
	if !ok || a.A[0] != 198 || a.A[1] != 18 || backend.dns.Load() != before {
		t.Fatal("company exception covered an unrelated name")
	}
	if os.Getenv("GOCONNECT_TEST_NATIVE_DNS") == "1" {
		lease, err := acquireManagedDNS(port, scope)
		if err != nil {
			t.Fatal(err)
		}
		defer lease.close()
		if err = waitManagedDNS(port, scope, true); err != nil {
			t.Fatal(err)
		}
		lookup, err := exec.Command("/usr/bin/dscacheutil", "-q", "host", "-a", "name", "native."+scope).CombinedOutput()
		if err != nil || !strings.Contains(string(lookup), netip.AddrFrom4(want).String()) {
			t.Fatalf("native lookup did not receive the approved company address: %v %s", err, lookup)
		}
		if err = lease.close(); err != nil {
			t.Fatal(err)
		}
		t.Log("the system used the isolated company resolver and released its temporary rule")
	}
	if err = gate.command(context.Background(), companyCommand{ExpectedRevision: gate.snapshot().Revision, Generation: companyTestGeneration, Action: "block"}); err != nil {
		t.Fatal(err)
	}
	before = backend.dns.Load()
	reply, err := queryManagedDNS(port, "blocked."+scope, "udp")
	if err != nil || len(reply.Answers) != 0 || reply.RCode == dnsmessage.RCodeSuccess || backend.dns.Load() != before {
		t.Fatalf("a disconnected company suffix became resolvable: %v %v", reply.RCode, err)
	}
}

// Both exits terminate in independent loopback echoes. This exercises the
// shipped controller, connection IDs, DNS cache and rules without a system TUN.
func exerciseCompanyAccess(t *testing.T, core companyCore, gate *companyGate, claim companyBackendClaim, r routeRequest, front proxy.Dialer, primary net.Conn, socks uint16) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	direct := &companyPrimaryFixture{}
	go func() { _ = (&bridge.SOCKSServer{Token: r.Token, Dialer: direct}).Serve(ctx, l) }()
	native := newAddressPolicyDNS(t, "10.201.0.8")
	r.managedDNS.resolvers[0].port = native.port
	r.TransparentRouting = true
	if r.RoutingMode == modeWhitelist {
		r.AppPaths = []string{"/Applications/Fixture.app"}
	}
	const name = "git.corp.example.invalid"
	r.DirectDomains = []domainRule{{Domain: name}}
	c := transparentConnection{original: originalNetwork{Interface: "lo0"}, device: "utun999", port: core.port}
	switchTo := func(mode string) {
		t.Helper()
		p := gate.reservation
		p.AccessMode = mode
		p.GatewayHost = "vpn.example.invalid"
		p.GatewayPort = 443
		r.Company = &p
		plan, err := c.companyPlanFor(r)
		if err != nil {
			t.Fatal(err)
		}
		cfg := c.companyConfig(plan, gate)
		// Use the listener to represent a listed app, as in the managed DNS
		// tests. Process attribution requires a separately installed TUN.
		rules := cfg["rules"].([]string)
		for i, rule := range rules {
			if strings.HasPrefix(rule, "PROCESS-PATH-REGEX,") {
				parts := strings.Split(rule, ",")
				rules[i] = fmt.Sprintf("IN-PORT,%d,%s", socks, parts[len(parts)-1])
			}
		}
		cfg["tun"].(map[string]any)["enable"] = false
		cfg["socks-port"] = socks
		cfg["log-level"] = "warning"
		cfg["proxies"].([]map[string]any)[1] = map[string]any{"name": "OriginalNetwork", "type": "socks5", "server": "127.0.0.1", "port": l.Addr().(*net.TCPAddr).Port, "username": "goconnect", "password": r.Token, "udp": true}
		cfg["dns"].(map[string]any)["nameserver"] = native.upstream()
		if err = core.reload(ctx, cfg); err != nil {
			t.Fatalf("reload %s: %v", mode, err)
		}
		if err = core.retire(ctx); err != nil {
			t.Fatalf("retire %s: %v", mode, err)
		}
		gate.mu.Lock()
		gate.publishAccess(plan)
		gate.mu.Unlock()
		echoCompany(t, primary)
	}
	lookup := func(last byte) {
		t.Helper()
		reply, err := queryManagedDNS(r.managedDNS.port, name, "tcp")
		if last == 0 {
			if err == nil && len(reply.Answers) != 0 {
				t.Fatalf("blocked DNS answered %v", reply.Answers)
			}
			return
		}
		if err != nil || len(reply.Answers) != 1 {
			t.Fatalf("expected .%d DNS reply: %v %v", last, reply.Answers, err)
		}
		a, ok := reply.Answers[0].Body.(*dnsmessage.AResource)
		if !ok || a.A != [4]byte{10, 201, 0, last} {
			t.Fatalf("wrong DNS answer: %v", reply.Answers)
		}
	}
	// Use a separate IP from both DNS answers. In whitelist mode the core
	// can associate a literal address with its previously resolved domain.
	const literal = "10.201.0.77"
	echoHTTP := func(conn net.Conn, host string) {
		t.Helper()
		conn.SetDeadline(time.Now().Add(3 * time.Second))
		msg := "GET / HTTP/1.1\r\nHost: " + host + "\r\n\r\n"
		if _, err := io.WriteString(conn, msg); err != nil {
			t.Fatal(err)
		}
		reply := make([]byte, len(msg))
		if _, err := io.ReadFull(conn, reply); err != nil || string(reply) != msg {
			t.Fatalf("HTTP echo: %v", err)
		}
	}
	for i := 0; i < 2; i++ {
		switchTo(companyDirect)
		lookup(8)
		before := direct.business.Load()
		old, err := front.Dial("tcp", literal+":443")
		if err != nil {
			t.Fatal(err)
		}
		echoHTTP(old, literal)
		if direct.business.Load() != before+1 {
			t.Fatal("company direct took wrong path")
		}
		count := native.queries.Load()
		switchTo(companyVPN)
		old.SetReadDeadline(time.Now().Add(2 * time.Second))
		if _, err = old.Read(make([]byte, 1)); err == nil || os.IsTimeout(err) {
			t.Fatalf("stale company stream: %v", err)
		}
		old.Close()
		lookup(0)
		gen := fmt.Sprintf("00000000-0000-4000-8000-%012d", 80+i)
		activateCompanyGate(t, gate, claim, gen)
		lookup(9)
		if native.queries.Load() != count {
			t.Fatal("VPN DNS escaped to direct resolver")
		}
		conn, err := front.Dial("tcp", name+":443")
		if err != nil {
			t.Fatal(err)
		}
		echoCompany(t, conn)
		conn.Close()
		if direct.business.Load() != before+1 {
			t.Fatal("company direct rule survived VPN switch")
		}
		if err = gate.command(ctx, companyCommand{ExpectedRevision: gate.snapshot().Revision, Generation: gen, Action: "block"}); err != nil {
			t.Fatal(err)
		}
		switchTo(companyOff)
		before = direct.business.Load()
		conn, err = front.Dial("tcp", literal+":443")
		if err != nil {
			t.Fatal(err)
		}
		echoHTTP(conn, literal)
		conn.Close()
		if direct.business.Load() != before {
			t.Fatal("direct scope survived off")
		}
		lookup(8)
		exact, err := front.Dial("tcp", name+":443")
		if err != nil {
			t.Fatal(err)
		}
		echoHTTP(exact, name)
		exact.Close()
		if direct.business.Load() != before+1 {
			t.Fatal("off did not restore the pre-existing direct domain")
		}
		echoCompany(t, primary)
	}
}
