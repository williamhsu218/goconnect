package main

import (
	"errors"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestExplicitProxyNeverCapturesSystem(t *testing.T) {
	r := proxyFrontRequest{Port: 31001, Token: strings.Repeat("x", 40), Password: strings.Repeat("p", 40), DirectDomains: []domainRule{{Domain: "example.org", IncludeSubdomains: true}}}
	if err := r.validate(); err != nil {
		t.Fatal(err)
	}
	cfg := makeProxyFrontConfig(r, []localNetworkRoute{{Interface: "en0", Prefix: netip.MustParsePrefix("192.168.31.0/24")}})
	for _, key := range []string{"tun", "dns", "sniffer"} {
		if cfg[key].(map[string]any)["enable"] != false {
			t.Fatalf("%s captures system", key)
		}
	}
	if cfg["bind-address"] != "127.0.0.1" || cfg["allow-lan"] != false || cfg["find-process-mode"] != "off" {
		t.Fatal("unsafe ingress")
	}
	rules := cfg["rules"].([]string)
	if rules[len(rules)-1] != "MATCH,GoConnect" {
		t.Fatal("unexpected direct fallback")
	}
	joined := strings.Join(rules, "\n")
	for _, want := range []string{"DOMAIN-SUFFIX,example.org,DIRECT", "IP-CIDR,192.168.31.0/24,DIRECT,no-resolve"} {
		if !strings.Contains(joined, want) {
			t.Fatal(want)
		}
	}
	if strings.Contains(joined, "PROCESS") {
		t.Fatal("process classification enabled")
	}
}

func TestLiveNativeServiceRuntimeDependencies(t *testing.T) {
	runtime := os.Getenv("GOCONNECT_TEST_RUNTIME")
	if runtime == "" {
		t.Skip("packaged runtime required")
	}
	target := t.TempDir()
	if err := copyServiceRuntime(runtime, target); err != nil {
		t.Fatal(err)
	}
	before, err := runtimeRevision(runtime)
	if err != nil {
		t.Fatal(err)
	}
	after, err := runtimeRevision(target)
	if err != nil || before != after {
		t.Fatalf("copy integrity: %v", err)
	}
	if out, err := exec.Command(filepath.Join(target, "bin/openconnect"), "--version").CombinedOutput(); err != nil {
		t.Fatalf("native runtime could not load: %s %v", out, err)
	}
	if err := os.WriteFile(filepath.Join(target, "share/cacert.pem"), []byte("changed roots"), 0600); err != nil {
		t.Fatal(err)
	}
	changed, err := runtimeRevision(target)
	if err != nil || changed == before {
		t.Fatal("CA roots missing from pinned revision")
	}
}

func TestStopChildAlsoStopsOrphanedHookGroup(t *testing.T) {
	cmd := exec.Command("/bin/sh", "-c", "/bin/sleep 60 & exit 0")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	done := make(chan error, 1)
	// Simulate OpenConnect leader exiting while its script child still exists.
	done <- cmd.Wait()
	start := time.Now()
	if err := stopChild(cmd, done); err != nil {
		t.Fatal(err)
	}
	if time.Since(start) > 3*time.Second {
		t.Fatal("hook group cleanup exceeded bound")
	}
	if !errors.Is(syscall.Kill(-cmd.Process.Pid, 0), syscall.ESRCH) {
		t.Fatal("hook survived leader cleanup")
	}
}

func TestProxyAnnouncementBoundedExactAndSingleUse(t *testing.T) {
	name := "Mixed(http+socks)[GoConnectLocal]"
	a := newProxyAnnouncement(name)
	for _, invalid := range []string{
		"SOCKS[GoConnectUpstream] proxy listening at: 127.0.0.1:64000",
		name + " proxy listening at: 0.0.0.0:64000",
		name + " proxy listening at: 127.0.0.1:80",
		name + " proxy listening at: 127.0.0.1:70000",
		name + " proxy listening at: 127.0.0.1:49002broken",
		strings.Repeat("x", 2048) + name + " proxy listening at: 127.0.0.1:64000",
	} {
		a.Write([]byte(invalid + "\n"))
		if a.complete || len(a.ready) != 0 || len(a.buf) != 0 {
			t.Fatal("accepted invalid message")
		}
	}
	for _, message := range []string{"level=info msg=\"Mixed(http+", "socks)[GoConnectLocal] proxy listening at: 127.0.0.1:5", "2310\"\n", name + " proxy listening at: 127.0.0.1:53100\n"} {
		if n, err := a.Write([]byte(message)); n != len(message) || err != nil {
			t.Fatal(n, err)
		}
	}
	if !a.complete || len(a.ready) != 1 || <-a.ready != 52310 || a.buf != nil {
		t.Fatal("missing first fragmented announcement or retained subsequent logs")
	}
}

func TestLocalProxyCompanyScopePrecedesBroadDirectRules(t *testing.T) {
	scope := &localCompanyScope{Mode: companyVPN, Networks: []string{"10.201.0.0/16"}, Domains: []string{"office.example"}}
	r := proxyFrontRequest{Company: scope, Port: 31999, Token: strings.Repeat("t", 32), Password: strings.Repeat("p", 32),
		DirectDomains: []domainRule{{Domain: "10.0.0.0/8"}}, ruleSet: fixtureRules(t, "+.office.example\n")}
	for _, mode := range []string{companyVPN, companyDirect} {
		scope.Mode = mode
		if err := r.validate(); err != nil {
			t.Fatal(err)
		}
		cfg := makeProxyFrontConfig(r, []localNetworkRoute{{Interface: "en0", Prefix: netip.MustParsePrefix("10.201.0.0/16")}})
		rules := cfg["rules"].([]string)
		target := "REJECT"
		if mode == companyDirect {
			target = "DIRECT"
		}
		policy := strings.Join(rules, "\n")
		for _, match := range []string{"IP-CIDR,10.201.0.0/16," + target + ",no-resolve", "DOMAIN-SUFFIX,office.example," + target} {
			i := strings.Index(policy, match)
			if i < 0 || i > strings.Index(policy, "IP-CIDR,10.201.0.0/16,DIRECT") || i > strings.Index(policy, "IP-CIDR,10.0.0.0/8") || i > strings.Index(policy, "RULE-SET,GoConnectDirectDomains") {
				t.Fatal("missing company protection or unsafe precedence", match)
			}
		}
	}
	for _, bad := range []localCompanyScope{
		{Mode: "unrecognized", Networks: scope.Networks},
		{Mode: companyVPN, Networks: []string{"0.0.0.0/0"}},
		{Mode: companyVPN, Networks: scope.Networks, Domains: []string{"bad.example,DIRECT"}},
	} {
		r.Company = &bad
		if r.validate() == nil {
			t.Fatal("accepted invalid company scope")
		}
	}
}
