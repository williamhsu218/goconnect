package main

import (
	"net/netip"
	"os"
	"path/filepath"
	"testing"
)

// Keep both roles on the very same SOCKS listener. Only their actual signed
// parent chains distinguish a listed direct app from an independent process.
func TestNativeDirectAppDNSRouting(t *testing.T) {
	if os.Getenv("GOCONNECT_TEST_RUNTIME") == "" {
		t.Skip("requires packaged runtime and signed child fixture")
	}
	root, other, child, _, _ := nativeChildFixture(t, "")
	run := &nativeChildRun{}
	t.Run("after-pool-conflict", func(t *testing.T) {
		r := fakeIPConflictRequest()
		r.RoutingMode, r.DirectAppDNS, r.AppPaths = modeGlobal, true, []string{root}
		r.processOwnerUID = uint32(os.Getuid())
		// Only the injected preflight sees a conflict. Never add an OS route.
		var selected routeRequest
		err := withValidatedTransparentAddresses(r, transparentAddressSpace{},
			func() ([]netip.Prefix, error) { return nil, nil },
			func() ([]netip.Prefix, error) { return []netip.Prefix{managedDNSPools[0]}, nil },
			func(plan routeRequest) error { selected = plan; return nil })
		if err != nil || selected.fakeIPPool != managedDNSPools[1] {
			t.Fatalf("pool selection: %v (%v)", selected.fakeIPPool, err)
		}
		f := newAddressPolicyCore(t, modeGlobal, selected, nil, "192.0.2.41", "203.0.113.42", addressPolicyOptions{child: run})
		parent := filepath.Join(root, "Contents/MacOS/Parent")
		otherParent := filepath.Join(other, "Contents/MacOS/Parent")
		for _, seq := range []struct {
			host        string
			directFirst bool
		}{
			{"direct-first.policy.example", true},
			{"proxy-first.policy.example", false},
		} {
			t.Run(seq.host, func(t *testing.T) {
				beforeNative, beforeProxy := f.native.queries.Load(), f.proxied.queries.Load()
				addr := f.query(t, seq.host)
				if !selected.fakeIPPool.Contains(netip.MustParseAddr(addr)) || f.native.queries.Load() != beforeNative || f.proxied.queries.Load() != beforeProxy {
					t.Fatal("expected only a mapped address before process attribution")
				}
				for _, network := range []string{"tcp", "udp"} {
					for _, direct := range []bool{seq.directFirst, !seq.directFirst} {
						label, exe, role, exit, ip := "independent", child, "child", "GoConnect", "203.0.113.42"
						if direct {
							label, exe, role, exit, ip = "listed", parent, "parent", "OriginalNetwork", "192.0.2.41"
						} else if !seq.directFirst {
							label, exe, role = "other-app", otherParent, "parent"
						}
						t.Run(network+"/"+label, func(t *testing.T) {
							want := exit
							var args []string
							if network == "udp" {
								args = []string{"GOCONNECT_APP_CHILD_UDP=1"}
								want += ":child"
							}
							n, p := f.native.queries.Load(), f.proxied.queries.Load()
							got := nativeChildRequest(t, exe, child, role, f, addr, args...)
							if got != want {
								t.Fatalf("response from %q, want %q", got, want)
							}
							if (direct && f.proxied.queries.Load() != p) || (!direct && f.native.queries.Load() != n) {
								t.Fatal("query escaped to wrong resolver")
							}
							if network == "tcp" && ((direct && f.native.queries.Load() == n) || (!direct && f.proxied.queries.Load() == p)) {
								t.Fatal("first request did not use selected resolver")
							}
							select {
							case dst := <-f.seen[exit]:
								if dst != ip+":8080" {
									t.Fatalf("wrong resolved destination %s", dst)
								}
							default:
								t.Fatal("missing backend destination")
							}
						})
					}
				}
			})
		}
	})
	got, want, err := checkChildOwnership([]*nativeChildRun{run})
	t.Logf("identified socket owners: TCP %d/%d, UDP %d/%d", got.tcp, want.tcp, got.udp, want.udp)
	if err != nil {
		t.Error(err)
	}
	if want != (childConnections{tcp: 4, udp: 4}) {
		t.Error("require four TCP and four UDP checks")
	}
}
