package main

import (
	"context"
	"errors"
	"net/netip"
	"syscall"
	"testing"
)

func TestRuleSetDialOnlyExactPresets(t *testing.T) {
	const base = "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/"
	const source = base + "geosite/cn.list"
	ctx := context.Background()
	for _, url := range []string{source, base + "geoip/cn.list"} {
		var bound netip.Addr
		denied := errors.New("no verified tunnel")
		control := ruleSetDialControl(url, func(ip netip.Addr, _ syscall.RawConn) error {
			bound = ip
			return denied
		})
		for _, ip := range []string{"198.18.0.4", "198.19.0.4", "198.19.128.4", "198.19.223.254"} {
			bound = netip.Addr{}
			if err := control(ctx, "tcp4", ip+":443", nil); err != denied || bound.String() != ip {
				t.Fatalf("missing mapping or ignored pin failure for %s: %v", ip, err)
			}
		}
		bound = netip.Addr{}
		for _, bad := range []string{
			"127.0.0.1:443", "10.1.2.3:443", "169.254.169.254:443", "[::ffff:198.18.0.4]:443",
			"198.18.0.0:443", "198.18.0.3:443", "198.18.255.255:443", "198.19.0.1:443",
			"198.19.223.255:443", "198.19.224.4:443", systemCaptureAddress + ":443", "198.18.0.4:8443",
		} {
			if control(ctx, "tcp4", bad, nil) == nil {
				t.Fatalf("allowed protected endpoint %s", bad)
			}
		}
		if control(ctx, "tcp6", "198.18.0.4:443", nil) == nil ||
			control(ctx, "tcp4", "8.8.8.8:443", nil) != nil || bound.IsValid() {
			t.Fatal("mapping exception used for wrong network or non-mapped address")
		}
	}
	for _, other := range []string{
		"https://rules.example/cn.list", "https://raw.githubusercontent.com/other/list",
		"https://raw.githubusercontent.com.example/MetaCubeX/meta-rules-dat/meta/geo/geosite/cn.list",
		base + "geosite/../geosite/cn.list", base + "geosite/%63n.list", source + "?key=x", source + "#x", source + ".txt",
	} {
		control := ruleSetDialControl(other, func(netip.Addr, syscall.RawConn) error {
			t.Fatal("non-preset requested a mapping")
			return nil
		})
		if control(ctx, "tcp4", "198.18.2.45:443", nil) == nil || control(ctx, "tcp4", "8.8.8.8:443", nil) != nil {
			t.Fatal("changed public-only policy", other)
		}
	}
}

func TestRuleSetMappingRejectsUnmanagedDNS(t *testing.T) {
	local := netip.MustParseAddr("127.0.0.1")
	other := netip.MustParseAddr("192.0.2.1")
	for _, r := range []nativeResolver{
		{}, {servers: []netip.Addr{local}, port: 53}, {servers: []netip.Addr{local}, port: 65536},
		{servers: []netip.Addr{other}, port: 1053}, {servers: []netip.Addr{local, other}, port: 1053},
	} {
		if matchesRuleSetMapping(r, netip.MustParseAddr("198.18.0.4")) {
			t.Fatal("unmanaged resolver accepted")
		}
	}
}

func TestLiveRuleSetMappingRequiresCurrentDNS(t *testing.T) {
	for i, pool := range managedDNSPools {
		t.Run(pool.Masked().String(), func(t *testing.T) {
			mode := modeWhitelist
			if i%2 == 0 {
				mode = modeGlobal
			}
			f := newAddressPolicyCore(t, mode, routeRequest{fakeIPPool: pool, DirectAppDNS: mode == modeGlobal},
				nil, "192.0.2.40", "203.0.113.42")
			r := nativeResolver{servers: []netip.Addr{netip.MustParseAddr("127.0.0.1")}, port: int(f.dns)}
			ip := netip.MustParseAddr(f.query(t, domesticRulesHost))
			other := netip.MustParseAddr(f.query(t, "other.example"))
			if !pool.Contains(ip) || !ruleSetMappingAddress(ip) || !matchesRuleSetMapping(r, ip) ||
				matchesRuleSetMapping(r, other) || matchesRuleSetMapping(r, ip.Next().Next()) {
				t.Fatal("missing current mapping or accepted a stale/foreign address")
			}
			if f.native.queries.Load() != 0 || f.proxied.queries.Load() != 0 {
				t.Fatal("mapping check escaped the local resolver")
			}
		})
	}
}
