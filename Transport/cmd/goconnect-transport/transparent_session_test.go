package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

// Synthetic kernel: native Darwin table formatting and real production route
// arguments. It is the only command boundary reachable by lifecycle tests.
type lifecycleNetwork struct {
	routes                map[string]transparentRoute
	gateway6              string
	adds, deletes         int
	noDelete, readFailure bool
	afterAdd              func(transparentRoute)
}

func lifecycleRouteKey(r transparentRoute) string {
	return fmt.Sprintf("%s|%s|%s|%t", r.Prefix, r.Interface, r.Gateway, r.Scoped)
}
func (n *lifecycleNetwork) command(name string, args ...string) ([]byte, error) {
	if name == "/usr/sbin/netstat" {
		if n.readFailure {
			return nil, context.DeadlineExceeded
		}
		family := args[len(args)-1]
		out := "default 192.168.1.1 UGScg en0\n"
		if family == "inet6" {
			out = "default " + n.gateway6 + " UGcg en0\n"
		}
		for _, r := range n.routes {
			if strings.TrimPrefix(routeFamily(r.Prefix), "-") != family {
				continue
			}
			dst, gw, flags := r.Prefix, r.Gateway, "US"
			if r.Scoped {
				dst = "default"
				flags += "GI"
			} else if gw != "" {
				dst = strings.Split(dst, "/")[0]
				flags += "GH"
			}
			if gw == "" {
				gw = r.Interface
			}
			out += fmt.Sprintf("%s %s %s %s\n", dst, gw, flags, r.Interface)
		}
		return []byte(out), nil
	}
	if name != "/sbin/route" {
		panic("unexpected real command boundary: " + name)
	}
	if args[1] == "get" {
		return []byte("interface: en0\n"), nil
	}
	r := transparentRoute{Interface: "en0"}
	for i, arg := range args {
		switch arg {
		case "-net":
			r.Prefix = args[i+1]
		case "-host":
			r.Prefix = args[i+1] + "/32"
			if args[2] == "-inet6" {
				r.Prefix = args[i+1] + "/128"
			}
		case "-ifscope":
			r.Scoped = true
			r.Interface = args[i+1]
		case "-interface":
			r.Interface = args[i+1]
		}
	}
	if r.Scoped || r.Interface == "en0" {
		r.Gateway = args[len(args)-1]
	}
	key := lifecycleRouteKey(r)
	if args[1] == "add" {
		n.adds++
		n.routes[key] = r
		if n.afterAdd != nil {
			n.afterAdd(r)
		}
	} else if args[1] == "delete" {
		n.deletes++
		if n.noDelete && r.Prefix == "0.0.0.0/1" {
			return []byte("delete net: entry in use"), nil
		}
		delete(n.routes, key)
	} else {
		panic("unexpected route action")
	}
	return nil, nil
}

type fixtureDNSLease struct {
	removed, replaced bool
	closeErr          error
}

func (l *fixtureDNSLease) intact() bool { return !l.removed && !l.replaced }
func (l *fixtureDNSLease) close() error {
	l.removed = true
	return l.closeErr
}

func TestDNSHealthRetryRequiresContinuousOwnership(t *testing.T) {
	for _, tc := range []struct {
		name   string
		probes int
		check  string
	}{
		{"healthy", 1, ""},
		{"transient-timeout", 2, ""},
		{"persistent-timeout", 2, "dns_listener_timeout"},
		{"bad-answer", 1, "dns_listener_failed"},
		{"bad-retry", 2, "dns_listener_failed"},
		{"company-lost", 0, "company_dns_lost"},
		{"company-lost-on-retry", 2, "company_dns_lost"},
		{"main-lost-before-retry", 1, "dns_lease_lost"},
		{"revoked-before-retry", 1, ""},
		{"revoked-during-retry", 2, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			main := &fixtureDNSLease{}
			company := &fixtureDNSLease{replaced: tc.name == "company-lost"}
			gate := &companyGate{dnsLeases: []managedDNSLease{company}}
			log := newSessionExitDiagnostics()
			c := transparentConnection{control: &controlFiles{}, exitLog: log}
			c.control.request.managedDNS = &managedDNSPlan{port: 15353}
			probes := 0
			c.ops.checkDNS = func(port uint16) error {
				probes++
				if probes > 2 || port != 15353 {
					t.Fatal("unexpected probe", probes, port)
				}
				switch {
				case tc.name == "healthy":
					return nil
				case tc.name == "bad-answer" || (tc.name == "bad-retry" && probes == 2):
					return errors.New("invalid DNS reply")
				case tc.name == "main-lost-before-retry":
					main.replaced = true
				case tc.name == "company-lost-on-retry" && probes == 2:
					company.replaced = true
				}
				if probes == 1 || tc.name == "persistent-timeout" {
					return fmt.Errorf("read: %w", os.ErrDeadlineExceeded)
				}
				return nil
			}
			err := c.checkDNSHealth(gate, main, func() error {
				if tc.name == "revoked-before-retry" || (tc.name == "revoked-during-retry" && probes == 2) {
					return errSessionEnded
				}
				return nil
			})
			if probes != tc.probes {
				t.Fatalf("got %d probes, want %d", probes, tc.probes)
			}
			if strings.HasPrefix(tc.name, "revoked-") {
				if !errors.Is(err, errSessionEnded) || log.first != nil {
					t.Fatal("session revocation was masked", err, log.first)
				}
			} else if tc.check == "" {
				if err != nil || log.first != nil {
					t.Fatal("healthy DNS stopped the session", err, log.first)
				}
			} else if err == nil || log.first == nil || log.first.Stage != "health_dns" || log.first.Reason != "dns_unavailable" || log.first.Check != tc.check {
				t.Fatal("missing DNS failure details", err, log.first)
			}
		})
	}
}

func TestTransparentProductionLifecycleFaults(t *testing.T) {
	for _, outcome := range []string{
		"disconnect", "bound-node", "bound-node-existing-pin", "secondary-interface-still-up", "lease-revoked", "cancel-during-route", "lease-revoked-during-route",
		"network-changed-before-ready", "network-changed-after-ready", "network-lost-after-ready", "network-changed-cleanup-failed", "ipv6-next-hop-changed",
		"capture-missing", "borrowed-direct-missing", "core-exit", "core-health-failed", "intermittent-health", "startup-timeout",
		"core-start-failed", "config-write-failed", "cleanup-no-effect", "cleanup-query-timeout", "directory-remove-failed", "core-stop-failed", "panic-after-ready",
		"dns-install-failed", "dns-owner-lost", "dns-owner-repaired", "dns-repair-throttled", "dns-listener-failed",
		"dns-repair-close-timeout", "dns-repair-install-unconfirmed",
		"dns-repair-revoked-during-check", "dns-repair-revoked-before-install", "dns-repair-revoked-during-install",
	} {
		t.Run(outcome, func(t *testing.T) {
			controlDir := controlFixture(t)
			control, err := openControl(filepath.Join(controlDir, "session.json"))
			if err != nil {
				t.Fatal(err)
			}
			defer control.close()
			control.request.TransparentRouting = true
			control.request.LiveRouting = true
			control.request.AppPaths = nil
			control.request.Gateway = "2001:db8::20"
			control.request.managedDNS = &managedDNSPlan{port: 15353, resolvers: []nativeResolver{{servers: []netip.Addr{netip.MustParseAddr("192.168.1.1")}, port: 53}}}
			var dnsLease *fixtureDNSLease
			dnsInstalls := 0
			revokeLease := func() {
				if err := os.Remove(filepath.Join(controlDir, "lease")); err != nil {
					t.Fatal(err)
				}
			}
			state := transparentState{Device: "utun100", State: "starting"}
			dir := recoveryFixture(t, state)
			path := filepath.Join(dir, "state.json")
			if outcome == "config-write-failed" {
				os.Remove(filepath.Join(dir, "config.json"))
				os.Mkdir(filepath.Join(dir, "config.json"), 0700)
			}
			borrowed := transparentRoute{Prefix: "0.0.0.0/0", Interface: "en0", Gateway: "192.168.1.1", Scoped: true}
			network := &lifecycleNetwork{routes: map[string]transparentRoute{lifecycleRouteKey(borrowed): borrowed}, gateway6: "fe80::1%en0"}
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			var records []diagnosticRecord
			log := newSessionExitDiagnostics()
			log.emit = func(event string, value int64, d diagnosticDetails) {
				records = append(records, diagnosticRecord{Event: event, Value: value, Details: &d})
			}
			var core *exec.Cmd
			var coreDone <-chan error
			readiness, polls, clock := 0, 0, 0
			network.afterAdd = func(r transparentRoute) {
				if r.Prefix == "0.0.0.0/1" {
					if outcome == "cancel-during-route" {
						cancel()
					}
					if outcome == "lease-revoked-during-route" {
						os.Remove(filepath.Join(controlDir, "lease"))
					}
				}
			}
			ops := defaultTransparentRuntime()
			ops.command = network.command
			ops.monitorHealth = nil // The fixture never contacts public probe endpoints.
			ops.installDNS = func(_ *managedDNSPlan, checkSession func() error) (managedDNSLease, error) {
				if dnsInstalls == 1 && outcome == "dns-repair-revoked-before-install" {
					revokeLease()
				}
				if err := checkSession(); err != nil {
					return nil, err
				}
				dnsInstalls++
				if outcome == "dns-install-failed" {
					return nil, syscall.EIO
				}
				if dnsLease != nil && !dnsLease.removed {
					t.Fatal("replaced DNS without closing the previous lease")
				}
				dnsLease = &fixtureDNSLease{}
				if outcome == "dns-repair-close-timeout" {
					dnsLease.closeErr = syscall.ETIMEDOUT
				}
				if dnsInstalls > 1 {
					switch outcome {
					case "dns-owner-lost":
						dnsLease.replaced = true
					case "dns-repair-install-unconfirmed":
						dnsLease.closeErr = syscall.ETIMEDOUT
						return dnsLease, syscall.EIO
					case "dns-repair-revoked-during-install":
						revokeLease()
					}
				}
				return dnsLease, nil
			}
			ops.checkDNS = func(uint16) error {
				if outcome == "dns-listener-failed" {
					return syscall.ECONNREFUSED
				}
				if outcome == "dns-repair-revoked-during-check" && dnsLease.replaced {
					revokeLease()
				}
				return nil
			}
			if outcome == "directory-remove-failed" {
				ops.removeDirectory = func(string) error { return syscall.EACCES }
			}
			ops.now = func() time.Time { clock++; return time.Unix(1000, 0).Add(time.Duration(clock) * 6 * time.Second) }
			ops.ticks = func() (<-chan time.Time, func()) {
				tick := time.NewTicker(2 * time.Millisecond)
				return tick.C, tick.Stop
			}
			ops.network = func(ownDevice string) (originalNetwork, error) {
				if outcome == "secondary-interface-still-up" {
					if polls > 0 && ownDevice != "utun100" {
						t.Fatal("active lookup has no capture interface")
					}
					return primaryPhysicalNetworkWith(ownDevice, func(_ string, args ...string) ([]byte, error) {
						if strings.Contains(strings.Join(args, " "), "-ifscope") {
							return []byte("gateway: 192.168.2.1\ninterface: en1\n"), nil
						}
						return []byte("gateway: 192.168.1.1\ninterface: en0\n"), nil
					})
				}
				if outcome == "network-lost-after-ready" && polls > 0 {
					return originalNetwork{}, errNoScopedPhysicalNetwork
				}
				changedAfterReady := polls > 0 && (outcome == "network-changed-after-ready" || outcome == "network-changed-cleanup-failed")
				if outcome == "network-changed-before-ready" || changedAfterReady {
					return originalNetwork{Interface: "en1", Gateway: "192.168.2.1"}, nil
				}
				return originalNetwork{Interface: "en0", Gateway: "192.168.1.1"}, nil
			}
			ops.startCore = func(string, string, string) (*exec.Cmd, error) {
				if outcome == "core-start-failed" {
					return nil, syscall.EIO
				}
				core = exec.Command("/bin/sleep", "60")
				core.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
				return core, core.Start()
			}
			ops.stopCore = func(cmd *exec.Cmd, done <-chan error) error {
				if dnsLease != nil && !dnsLease.removed {
					t.Error("core stopped before removing system DNS")
				}
				coreDone = done
				if outcome == "core-stop-failed" {
					return syscall.EIO
				}
				return stopChild(cmd, done)
			}
			defer func() {
				if outcome == "core-stop-failed" && core != nil {
					_ = stopChild(core, coreDone)
				}
			}()
			ops.readiness = func(*http.Client, uint16, string, string) (bool, diagnosticDetails) {
				readiness++
				if outcome == "startup-timeout" || ((outcome == "core-health-failed" || outcome == "intermittent-health") && readiness > 1) {
					if outcome == "intermittent-health" && readiness == 4 {
						return true, diagnosticDetails{Reason: "success"}
					}
					return false, diagnosticDetails{Reason: "tun_missing"}
				}
				return true, diagnosticDetails{Reason: "success"}
			}
			ops.poll = func(c *controlFiles, _ *http.Client, _ uint16) error {
				polls++
				c.write("ready")
				if polls > 1 {
					if outcome == "secondary-interface-still-up" || strings.HasPrefix(outcome, "bound-node") {
						cancel()
					}
					if outcome == "dns-owner-repaired" && dnsInstalls >= 2 {
						cancel()
					}
					if outcome == "dns-repair-throttled" {
						dnsLease.replaced = true
					}
					return nil
				}
				switch outcome {
				case "disconnect", "cleanup-no-effect", "cleanup-query-timeout", "directory-remove-failed", "core-stop-failed":
					network.noDelete = outcome == "cleanup-no-effect"
					network.readFailure = outcome == "cleanup-query-timeout"
					cancel()
				case "lease-revoked":
					os.Remove(filepath.Join(controlDir, "lease"))
				case "network-changed-cleanup-failed":
					network.noDelete = true
				case "ipv6-next-hop-changed":
					network.gateway6 = "fe80::2%en0"
				case "capture-missing":
					delete(network.routes, lifecycleRouteKey(transparentRoute{Prefix: "0.0.0.0/1", Interface: "utun100"}))
				case "borrowed-direct-missing":
					delete(network.routes, lifecycleRouteKey(borrowed))
				case "core-exit":
					core.Process.Kill()
				case "panic-after-ready":
					panic("SECRET_PANIC")
				case "dns-owner-lost", "dns-owner-repaired", "dns-repair-throttled", "dns-repair-close-timeout", "dns-repair-install-unconfirmed",
					"dns-repair-revoked-during-check", "dns-repair-revoked-before-install", "dns-repair-revoked-during-install":
					dnsLease.replaced = true
				}
				return nil
			}
			connection := transparentConnection{control: control, port: 19091, original: originalNetwork{Interface: "en0", Gateway: "192.168.1.1"}, outer: originalNetwork{Interface: "en0", Gateway: "fe80::1%en0"}, device: "utun100", statePath: path, state: &state, exitLog: log, ops: ops}
			if strings.HasPrefix(outcome, "bound-node") {
				control.request.Gateway = "203.0.113.13"
				control.request.BoundGateway = &boundGatewayState{Interface: "en0", Port: 12345}
				connection.outer = connection.original
				inherited := outcome == "bound-node-existing-pin"
				pin := transparentRoute{Prefix: "203.0.113.13/32", Gateway: connection.original.Gateway, Interface: "en0"}
				if inherited {
					network.routes[lifecycleRouteKey(pin)] = pin
				}
				connection.ops.command = func(name string, args ...string) ([]byte, error) {
					if name == "/sbin/route" && slices.Contains(args, control.request.Gateway) {
						if args[1] != "get" {
							t.Fatalf("touched host route: %v", args)
						}
						if slices.Contains(args, "-ifscope") {
							return []byte("gateway: 192.168.1.1\ninterface: en0\n"), nil
						}
						if _, ok := network.routes[lifecycleRouteKey(transparentRoute{Prefix: "0.0.0.0/1", Interface: "utun100"})]; ok && !inherited {
							return []byte("interface: utun100\n"), nil
						}
					}
					return network.command(name, args...)
				}
				defer func() {
					if _, ok := network.routes[lifecycleRouteKey(pin)]; ok != inherited || polls < 2 {
						t.Errorf("host route ownership or health failed, polls %d", polls)
					}
				}()
			}
			var recovered any
			var terminalError error
			result := func() (result error) {
				defer func() { recovered = recover() }()
				defer log.complete(&result)
				defer func() { terminalError = result }()
				defer control.finishSession(&result)
				result = connection.run(ctx)
				return result
			}()
			if len(records) < 2 {
				t.Fatal("lifecycle lost exit chain", records, result)
			}
			first, final := records[0].Details, records[len(records)-1].Details
			want := "context_canceled"
			switch outcome {
			case "lease-revoked", "lease-revoked-during-route",
				"dns-repair-revoked-during-check", "dns-repair-revoked-before-install", "dns-repair-revoked-during-install":
				want = "lease_missing"
			case "network-changed-before-ready", "network-changed-after-ready", "network-changed-cleanup-failed":
				want = "network_changed"
			case "network-lost-after-ready":
				want = "network_unavailable"
			case "ipv6-next-hop-changed":
				want = "gateway_changed"
			case "capture-missing", "borrowed-direct-missing":
				want = "route_missing"
			case "core-exit":
				want = "core_exited"
			case "core-health-failed", "intermittent-health":
				want = "core_unresponsive"
			case "startup-timeout":
				want = "core_start_timeout"
			case "core-start-failed", "config-write-failed":
				want = "operation_failed"
			case "panic-after-ready":
				want = "panic"
			case "dns-install-failed":
				want = "dns_install_failed"
			case "dns-owner-lost", "dns-repair-throttled", "dns-listener-failed", "dns-repair-install-unconfirmed":
				want = "dns_unavailable"
			case "dns-repair-close-timeout":
				want = "dns_restore_failed"
			}
			var wantDNSInstalls int
			switch outcome {
			case "dns-owner-repaired", "dns-owner-lost", "dns-repair-install-unconfirmed", "dns-repair-revoked-during-install":
				wantDNSInstalls = 2
			case "dns-repair-throttled":
				wantDNSInstalls = 1 + dnsRepairMaxInWindow
			case "dns-listener-failed", "dns-repair-close-timeout", "dns-repair-revoked-during-check", "dns-repair-revoked-before-install":
				wantDNSInstalls = 1
			}
			if wantDNSInstalls > 0 && dnsInstalls != wantDNSInstalls {
				t.Fatalf("got %d DNS installs, want %d", dnsInstalls, wantDNSInstalls)
			}
			if dnsLease != nil && !dnsLease.removed {
				t.Fatal("unwinding did not close the DNS lease")
			}
			if strings.HasPrefix(outcome, "dns-repair-revoked-") && (polls != 1 || result != nil) {
				t.Fatalf("revocation did not cleanly stop further polling: polls=%d, result=%v", polls, result)
			}
			if first.Reason != want || final.Reason != want {
				t.Fatalf("wrong first/final cause: %+v %+v, %v", first, final, result)
			}
			dnsCleanupFailed := outcome == "dns-repair-close-timeout" || outcome == "dns-repair-install-unconfirmed"
			if dnsCleanupFailed && (!errors.Is(result, syscall.ETIMEDOUT) || final.CleanupFailures != 1 ||
				len(final.Cleanup) != 1 || final.Cleanup[0].Reason != "dns_restore_failed") {
				t.Fatalf("DNS cleanup failure was lost: %+v, %v", final, result)
			}
			retained := dnsCleanupFailed || outcome == "network-changed-cleanup-failed" || outcome == "cleanup-no-effect" || outcome == "cleanup-query-timeout" || outcome == "directory-remove-failed" || outcome == "core-stop-failed"
			_, statErr := os.Stat(dir)
			if retained == os.IsNotExist(statErr) {
				t.Fatal("wrong journal retention", outcome, statErr)
			}
			if outcome == "core-stop-failed" && !final.StopFailed {
				t.Fatal("unconfirmed core death was lost")
			}
			if (outcome == "cleanup-no-effect" || outcome == "cleanup-query-timeout" || outcome == "directory-remove-failed") && (final.CleanupFailures == 0 || result == nil) {
				t.Fatal("cleanup failure reported success", final, result)
			}
			if outcome == "intermittent-health" && readiness != 7 {
				t.Fatal("healthy check did not reset failure counter", readiness)
			}
			if outcome == "panic-after-ready" && recovered != "SECRET_PANIC" {
				t.Fatal("panic swallowed", recovered)
			}
			if outcome == "panic-after-ready" && terminalError == nil {
				t.Fatal("panic would publish a successful stopped status")
			}
			snapshot, snapshotErr := readRouteSnapshot(filepath.Join(controlDir, "status"))
			wantState := "stopped"
			if terminalError != nil {
				wantState = "failed"
			}
			if snapshotErr != nil || snapshot.State != wantState {
				t.Fatal("wrong terminal status", snapshot.State, wantState, snapshotErr)
			}
			if wantConfirmed := !retained && recovered == nil; snapshot.CleanupConfirmed != wantConfirmed {
				t.Fatalf("cleanup confirmation = %v, want %v", snapshot.CleanupConfirmed, wantConfirmed)
			}
			wantCode := ""
			if outcome == "network-changed-after-ready" || outcome == "network-lost-after-ready" || outcome == "ipv6-next-hop-changed" {
				wantCode = "physical_network_changed"
			}
			if snapshot.FailureCode != wantCode {
				t.Fatalf("unexpected recovery signal for %s: %q", outcome, snapshot.FailureCode)
			}
			if !retained && len(state.Routes) != 0 {
				t.Fatal("owned routes retained after clean exit", state)
			}
			if outcome != "borrowed-direct-missing" {
				if _, ok := network.routes[lifecycleRouteKey(borrowed)]; !ok {
					t.Fatal("cleanup deleted borrowed system route")
				}
			}
			if outcome == "cancel-during-route" || outcome == "lease-revoked-during-route" {
				if network.adds != 3 {
					t.Fatal("continued mutation after revocation", network.adds)
				}
			}
			assertDiagnosticPrivate(t, records)
		})
	}
}
