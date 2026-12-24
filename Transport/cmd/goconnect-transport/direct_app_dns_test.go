package main

import (
	"errors"
	"net/netip"
	"slices"
	"strings"
	"testing"
)

func TestDirectAppDNSRequiresAnExplicitGlobalScope(t *testing.T) {
	r := fakeIPConflictRequest()
	r.OwnerPID, r.Token, r.SOCKSPort = 123, strings.Repeat("a", 72), 8080
	r.RoutingMode, r.AppPaths = modeGlobal, []string{"/Applications/Direct.app"}
	if r.validate() != nil || usesManagedDNSFakeIP(r) {
		t.Fatal("legacy global semantics changed")
	}
	r.DirectAppDNS = true
	if err := r.validate(); err != nil || !usesManagedDNSFakeIP(r) {
		t.Fatal(err)
	}
	cfg := makeTransparentConfig(r, "utun99", 19090, originalNetwork{Interface: "en0"}, nil, tailscaleBypass{})
	rules := cfg["rules"].([]string)
	if !slices.Contains(rules, processPathRule(r.AppPaths[0], "OriginalAddressPolicy")) || rules[len(rules)-1] != "MATCH,GoConnectAddressPolicy" {
		t.Fatal("incorrect global resolver policy", rules)
	}
	dns := cfg["dns"].(map[string]any)
	if dns["enhanced-mode"] != "fake-ip" || dns["fake-ip-range6"] != "" || !strings.Contains(dns["direct-nameserver"].([]string)[0], "192.168.1.1") || !strings.Contains(dns["nameserver"].([]string)[0], "#GoConnect") {
		t.Fatal("resolver sources changed")
	}
	if err := validateTransparentAddresses(r, transparentAddressSpace{interfaces: []netip.Prefix{netip.MustParsePrefix("198.18.4.1/32")}}); !errors.Is(err, errManagedDNSFakeIPConflict) {
		t.Fatal("conflict guard lost", err)
	}
	for _, change := range []func(*routeRequest){
		func(r *routeRequest) { r.AppPaths = nil }, func(r *routeRequest) { r.RoutingMode = modeWhitelist },
		func(r *routeRequest) { r.ProbeOnly = true }, func(r *routeRequest) { r.CompanyShared = true }, func(r *routeRequest) { r.TransparentRouting = false }, func(r *routeRequest) { r.LiveRouting = false },
	} {
		other := r
		change(&other)
		if other.validate() == nil {
			t.Fatal("invalid opt-in accepted")
		}
	}
}

func TestLiveGlobalDirectAppResolverIsolation(t *testing.T) {
	for _, network := range []string{"tcp", "udp"} {
		t.Run(network, func(t *testing.T) {
			f := newAddressPolicyCore(t, modeGlobal, routeRequest{DirectAppDNS: true}, nil, "192.0.2.41", "203.0.113.42")
			address := f.query(t, "shared.policy.example")
			if !netip.MustParsePrefix(managedDNSFakeIPRange).Contains(netip.MustParseAddr(address)) || f.proxied.queries.Load() != 0 || f.native.queries.Load() != 0 {
				t.Fatal("looked up name before socket attribution")
			}
			for _, direct := range []bool{true, false, true, false} {
				port, want, ip := f.listed, "GoConnect", "203.0.113.42"
				if direct {
					port, want, ip = f.unlisted, "OriginalNetwork", "192.0.2.41"
				}
				beforeProxy, beforeNative := f.proxied.queries.Load(), f.native.queries.Load()
				var body string
				var err error
				expected := want
				if network == "tcp" {
					body, err = f.request(port, address)
				} else {
					body, err = f.requestUDP(t, port, address)
					expected += ":policy-datagram"
				}
				if err != nil || body != expected {
					t.Fatalf("wrong exit %s, want %s, %v", body, expected, err)
				}
				if (direct && f.proxied.queries.Load() != beforeProxy) || (!direct && f.native.queries.Load() != beforeNative) {
					t.Fatal("query reached wrong DNS")
				}
				select {
				case dst := <-f.seen[want]:
					if dst != ip+":8080" {
						t.Fatal("wrong CDN address", dst)
					}
				default:
					t.Fatal("missing destination")
				}
			}
		})
	}
}

func TestLiveGlobalDirectAppDNSErrorsAndCompanyGate(t *testing.T) {
	f := newAddressPolicyCore(t, modeGlobal, routeRequest{DirectAppDNS: true}, nil, "192.0.2.41", "203.0.113.42")
	f.proxied.fail.Store(true)
	if body, err := f.request(f.listed, f.query(t, "failed-proxy.policy.example")); err == nil || body != "" || f.native.queries.Load() != 0 {
		t.Fatal("failed proxy switched to native", err)
	}
	// Use another resolver pair with a healthy proxy. Retries for the
	// preceding SERVFAIL must not count as fallback for the next name.
	n := newAddressPolicyCore(t, modeGlobal, routeRequest{DirectAppDNS: true}, nil, "192.0.2.41", "203.0.113.42")
	n.native.fail.Store(true)
	if body, err := n.request(n.unlisted, n.query(t, "failed-native.policy.example")); err == nil || body != "" || n.proxied.queries.Load() != 0 || n.native.queries.Load() == 0 {
		t.Fatal("failed native switched to proxy", err)
	}
	gate, _, _ := fixtureCompanyGate(t)
	blocked := newAddressPolicyCore(t, modeGlobal, routeRequest{Company: &gate.reservation, DirectAppDNS: true}, nil, "10.201.0.9", "10.201.0.9", addressPolicyOptions{configure: gate.configure})
	address := blocked.query(t, "alias.public.example")
	for _, port := range []uint16{blocked.listed, blocked.unlisted} {
		if body, err := blocked.request(port, address); err == nil || body != "" {
			t.Fatal("company address escaped gate", body)
		}
	}
	for exit, seen := range blocked.seen {
		if len(seen) > 0 {
			t.Fatal("blocked company flow reached", exit)
		}
	}
}

func TestLiveGlobalDirectAppDNSKeepsPeerAndCarrierSeparate(t *testing.T) {
	r := routeRequest{DirectAppDNS: true, Gateway: "203.0.113.13", BoundGateway: &boundGatewayState{"en2", 12345}}
	f := newAddressPolicyCore(t, modeGlobal, r, nil, "192.0.2.41", "203.0.113.13")
	if body, err := f.requestUDPPorts(t, f.listed, r.Gateway, 12345, 52000, r.Gateway); err != nil || body != "OriginalNetwork:policy-datagram|GoConnect:policy-datagram" {
		t.Fatal("node and WebRTC datagrams mixed", body, err)
	}
	if body, err := f.requestUDPPorts(t, f.unlisted, r.Gateway, 12345, 52000, r.Gateway); err != nil || body != "OriginalNetwork:policy-datagram|OriginalNetwork:policy-datagram" {
		t.Fatal("direct application lost its exit", body, err)
	}
}

// The peer is sent to a literal high port after the same socket learned its
// mapped endpoint through a DNS name. Different upstream associations would
// advertise a port on which the subsequent ICE checks cannot arrive.
func TestLiveWebRTCNamedDiscoveryAndLiteralPeerShareExit(t *testing.T) {
	for _, mode := range []string{modeGlobal, modeWhitelist} {
		t.Run(mode, func(t *testing.T) {
			r := routeRequest{DirectAppDNS: mode == modeGlobal,
				Gateway: "203.0.113.17", BoundGateway: &boundGatewayState{"en2", 12345}}
			f := newAddressPolicyCore(t, mode, r, nil, "192.0.2.41", "203.0.113.42")
			discovery := f.query(t, "stun.policy.example")
			initial := f.primary.accepted.Load()
			body, err := f.requestUDPPorts(t, f.listed, discovery, 3478, 52000, r.Gateway)
			if err != nil || body != "GoConnect:policy-datagram|GoConnect:policy-datagram" {
				t.Fatal("unexpected discovery or peer reply", body, err)
			}
			if n := f.primary.accepted.Load() - initial; n != 1 {
				t.Fatalf("discovery and peer opened %d different associations on the same socket", n)
			}
		})
	}
}

func TestLiveWebRTCSharedExitDoesNotConfuseAliasesOrDirectRules(t *testing.T) {
	for _, test := range []struct {
		name  string
		peer  string
		port  uint16
		want  int32
		other string
	}{
		{"sameIPDifferentPort", "203.0.113.42", 52000, 1, "GoConnect"},
		{"sameEndpointLiteral", "203.0.113.42", 3478, 2, "GoConnect"},
		{"sameEndpointAlias", "", 3478, 2, "GoConnect"},
		{"explicitDirectPeer", "198.51.100.7", 52000, 1, "OriginalNetwork"},
	} {
		t.Run(test.name, func(t *testing.T) {
			r := routeRequest{DirectAppDNS: true, DirectDomains: []domainRule{{Domain: "198.51.100.0/24"}}}
			f := newAddressPolicyCore(t, modeGlobal, r, nil, "192.0.2.41", "203.0.113.42")
			discovery := f.query(t, "stun.policy.example")
			peer := test.peer
			if peer == "" {
				peer = f.query(t, "second.policy.example")
				if peer == discovery {
					t.Fatal("fixture aliases unexpectedly identical")
				}
			}
			for _, reverse := range []bool{false, true} {
				first, second, p1, p2 := discovery, peer, uint16(3478), test.port
				a, b := "GoConnect", test.other
				if reverse {
					first, second, p1, p2, a, b = second, first, p2, p1, b, a
				}
				initial := f.primary.accepted.Load()
				body, err := f.requestUDPPorts(t, f.listed, first, p1, p2, second)
				if err != nil || body != a+":policy-datagram|"+b+":policy-datagram" {
					t.Fatal("unexpected reply", body, err)
				}
				if n := f.primary.accepted.Load() - initial; n != test.want {
					t.Fatalf("got %d associations, want %d", n, test.want)
				}
			}
			if f.native.queries.Load() != 0 {
				t.Fatal("protected query used native DNS")
			}
		})
	}
}
