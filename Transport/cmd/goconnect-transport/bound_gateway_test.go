package main

import (
	"errors"
	"strings"
	"testing"
)

func TestBoundGatewaySelection(t *testing.T) {
	network := func(string) (originalNetwork, error) {
		return originalNetwork{Interface: "en1", Gateway: "192.168.1.1"}, nil
	}
	for _, kind := range []string{"hysteria2", "vless"} {
		for _, port := range []any{12345, "12345"} {
			p := map[string]any{"type": kind, "port": port}
			b := bindSubscriptionGateway(p, "203.0.113.13", network)
			if b == nil || b.Interface != "en1" || b.Port != 12345 || p["interface-name"] != "en1" {
				t.Fatalf("%v %v", p, b)
			}
		}
	}
	for _, test := range []struct {
		kind, ip string
		port     int
		udp      bool
	}{
		{"ss", "203.0.113.13", 12345, true}, {"vless", "203.0.113.13", 12345, false}, {"vless", "203.0.113.13", 65536, true},
		{"hysteria2", "192.168.1.3", 443, true}, {"hysteria2", "100.64.0.1", 443, true}, {"vless", "2001:db8::1", 443, true},
	} {
		p := map[string]any{"type": test.kind, "port": test.port, "udp": test.udp}
		if bindSubscriptionGateway(p, test.ip, network) != nil || p["interface-name"] != nil {
			t.Fatalf("unexpected binding %v", test)
		}
	}
	p := map[string]any{"type": "hysteria2", "port": 443}
	if bindSubscriptionGateway(p, "203.0.113.13", func(string) (originalNetwork, error) {
		return originalNetwork{Interface: "utun1", Gateway: "192.168.1.1"}, nil
	}) != nil {
		t.Fatal("accepted tunnel")
	}
	n, err := parseSubscription([]byte("proxies: [{name: demo, server: 203.0.113.13, port: 443, type: hysteria2, interface-name: en9}]"))
	if err != nil || n[0].Proxy["interface-name"] != nil {
		t.Fatal("subscription must not choose an interface", err)
	}
}
func TestBoundGatewayValidation(t *testing.T) {
	r := routeRequest{OwnerPID: 12, Token: strings.Repeat("t", 32), SOCKSPort: 8080, LiveRouting: true, TransparentRouting: true, Gateway: "203.0.113.13", BoundGateway: &boundGatewayState{"en2", 443}}
	if err := r.validate(); err != nil || !r.usesBoundGateway() {
		t.Fatal(err)
	}
	for _, bad := range []boundGatewayState{{"utun0", 443}, {"en0 -ifscope en2", 443}, {"en1", 0}} {
		r.BoundGateway = &bad
		if r.validate() == nil {
			t.Fatal("accepted", bad)
		}
	}
	r.BoundGateway = &boundGatewayState{"en2", 443}
	r.ProbeOnly = true
	if r.validate() == nil {
		t.Fatal("probe cannot use scope")
	}
	r.ProbeOnly = false
	r.Company = &companyReservation{GatewayIPs: []string{r.Gateway}}
	if r.usesBoundGateway() {
		t.Fatal("company pin overridden")
	}
}
func TestBoundGatewayHealth(t *testing.T) {
	original := originalNetwork{Interface: "en1", Gateway: "192.168.1.1"}
	for _, tc := range []struct {
		peer, hop   string
		ok, changed bool
	}{
		{"utun99", "192.168.1.1", true, false}, {"en1", "192.168.1.1", false, false}, {"utun98", "192.168.1.1", false, false}, {"utun99", "192.168.1.2", false, true},
	} {
		ok, changed, err := inspectSessionGateway("203.0.113.13", original, "utun99", true, func(name string, args ...string) ([]byte, error) {
			if name != "/sbin/route" {
				t.Fatal(name)
			}
			switch strings.Join(args, " ") {
			case "-n get -inet -ifscope en1 203.0.113.13":
				return []byte("gateway: " + tc.hop + "\ninterface: en1\n"), nil
			case "-n get -inet 203.0.113.13":
				return []byte("interface: " + tc.peer + "\n"), nil
			}
			return nil, errors.New("unexpected route query")
		})
		if err != nil || ok != tc.ok || changed != tc.changed {
			t.Fatal(tc, ok, changed, err)
		}
	}
}
func TestLiveBoundGatewayPolicy(t *testing.T) {
	for _, mode := range []string{modeGlobal, modeWhitelist} {
		t.Run(mode, func(t *testing.T) {
			r := routeRequest{Gateway: "203.0.113.13", BoundGateway: &boundGatewayState{"en2", 12345}}
			f := newAddressPolicyCore(t, mode, r, nil, "203.0.113.13", "203.0.113.13")
			if got, err := f.request(f.listed, r.Gateway); err != nil || got != "OriginalNetwork" {
				t.Fatalf("TCP %q %v", got, err)
			}
			for _, port := range []uint16{443, 12345} {
				got, err := f.requestUDPPorts(t, f.listed, r.Gateway, port, 52000, r.Gateway)
				if err != nil || got != "OriginalNetwork:policy-datagram|GoConnect:policy-datagram" {
					t.Fatalf("carrier to peer %d %q %v", port, got, err)
				}
				got, err = f.requestUDPPorts(t, f.listed, r.Gateway, 52000, port, r.Gateway)
				if err != nil || got != "GoConnect:policy-datagram|OriginalNetwork:policy-datagram" {
					t.Fatalf("peer to carrier %d %q %v", port, got, err)
				}
			}
			if mode == modeWhitelist {
				if got, err := f.requestUDP(t, f.unlisted, r.Gateway); err != nil || got != "OriginalNetwork:policy-datagram" {
					t.Fatalf("unlisted %q %v", got, err)
				}
			}
		})
	}
}
