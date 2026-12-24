package main

// Transparent routing uses owned IP routes, never PF or per-app launch tags.
// The core's DIRECT adapter is pinned to the original physical interface;
// the VPN server has a specific bypass route before broad routes are installed.
import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type originalNetwork struct{ Interface, Gateway string }

var (
	errPhysicalNetwork         = errors.New("当前公网由其它 VPN 接管或网关无效，请检查原网络。")
	errNoScopedPhysicalNetwork = errors.New("找不到原网络接口")
)

type transparentRoute struct {
	Prefix, Interface, Gateway string
	Scoped                     bool `json:"scoped,omitempty"`
	Pending                    bool `json:"pending,omitempty"`
}
type transparentState struct {
	Device  string             `json:"device"`
	Routes  []transparentRoute `json:"routes"`
	State   string             `json:"state"`
	CorePID int                `json:"corePID,omitempty"`
}

func originalPhysicalNetwork(probe bool) (originalNetwork, error) {
	return originalPhysicalNetworkWith(probe, net.Interfaces, systemCommand)
}
func readPhysicalDefault(ownDevice string, command func(string, ...string) ([]byte, error), args ...string) (originalNetwork, error) {
	data, err := command("/sbin/route", args...)
	if err != nil {
		return originalNetwork{}, err
	}
	device := companyRouteInterface(data)
	// Darwin can return our split default when a family has no native default.
	// Only the current session's TUN may be ignored.
	if ownDevice != "" && device == ownDevice {
		return originalNetwork{}, errNoScopedPhysicalNetwork
	}
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) != 2 || fields[0] != "gateway:" {
			continue
		}
		gateway, err := netip.ParseAddr(fields[1])
		if physicalInterface.MatchString(device) && err == nil && !gateway.IsUnspecified() && (gateway.Zone() == "" || gateway.Zone() == device) {
			return originalNetwork{Interface: device, Gateway: gateway.String()}, nil
		}
		break
	}
	return originalNetwork{}, errPhysicalNetwork
}

func primaryPhysicalNetwork(ownDevice string) (originalNetwork, error) {
	return primaryPhysicalNetworkWith(ownDevice, systemCommand)
}

// The app reads the same default route used by the worker, after it has
// unwound the previous capture. This command needs no network service.
func reportRecoveryPath(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, time.Second)
	defer cancel()
	network, err := primaryPhysicalNetworkWith("", func(name string, args ...string) ([]byte, error) {
		command := exec.CommandContext(ctx, name, args...)
		command.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C"}
		return command.Output()
	})
	if err == nil {
		emit(map[string]string{"interface": network.Interface, "gateway": network.Gateway})
	}
	return err
}

func primaryPhysicalNetworkWith(ownDevice string, command func(string, ...string) ([]byte, error)) (originalNetwork, error) {
	network, ipv4Err := readPhysicalDefault(ownDevice, command, "-n", "get", "-inet", "default")
	if ipv4Err == nil || errors.Is(ipv4Err, errPhysicalNetwork) || readOnlyProbeTimeout(ipv4Err) {
		return network, ipv4Err
	}
	network, ipv6Err := readPhysicalDefault(ownDevice, command, "-n", "get", "-inet6", "default")
	if ownDevice != "" && missingPhysicalDefault(ipv4Err) && missingPhysicalDefault(ipv6Err) {
		return originalNetwork{}, errors.Join(errNoScopedPhysicalNetwork, ipv4Err, ipv6Err)
	}
	if errors.Is(ipv6Err, errNoScopedPhysicalNetwork) {
		// The IPv4 error was inconclusive. Preserve it for the caller.
		return originalNetwork{}, ipv4Err
	}
	return network, ipv6Err
}

func missingPhysicalDefault(err error) bool {
	var exit *exec.ExitError
	// route(8) reports a missing lookup as EX_NOHOST (68).
	return errors.Is(err, errNoScopedPhysicalNetwork) || errors.Is(err, syscall.ESRCH) ||
		(errors.As(err, &exit) && exit.ExitCode() == 68)
}

func originalPhysicalNetworkWith(probe bool, interfaces func() ([]net.Interface, error), command func(string, ...string) ([]byte, error)) (originalNetwork, error) {
	if !probe {
		return primaryPhysicalNetworkWith("", command)
	}
	// Isolated validation only: no default routes will be installed.
	ifaces, e := interfaces()
	if e != nil {
		return originalNetwork{}, e
	}
	var lastFailure error
	for _, i := range ifaces {
		if physicalInterface.MatchString(i.Name) && i.Flags&net.FlagUp != 0 {
			if n, e := readPhysicalDefault("", command, "-n", "get", "-inet", "-ifscope", i.Name, "default"); e == nil {
				return n, nil
			} else if diagnosticError(lastFailure).Reason != "system_timeout" {
				lastFailure = e
			}
		}
	}
	// IPv6-only physical networks have no IPv4 default. Preserve a timeout as
	// the primary failure instead of hiding it behind another family lookup.
	if diagnosticError(lastFailure).Reason != "system_timeout" {
		for _, i := range ifaces {
			if physicalInterface.MatchString(i.Name) && i.Flags&net.FlagUp != 0 {
				if n, e := readPhysicalDefault("", command, "-n", "get", "-inet6", "-ifscope", i.Name, "default"); e == nil {
					return n, nil
				} else {
					lastFailure = e
				}
			}
		}
	}
	if diagnosticError(lastFailure).Reason == "system_timeout" {
		return originalNetwork{}, fmt.Errorf("找不到原网络接口: %w", lastFailure)
	}
	return originalNetwork{}, errors.Join(errNoScopedPhysicalNetwork, lastFailure)
}

func transparentCapturePrefixes(probe bool) []string {
	if probe {
		return []string{"1.1.1.1/32", "203.0.113.0/24"}
	}
	return []string{"0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"}
}

func makeTransparentConfig(r routeRequest, device string, port uint16, original originalNetwork, local []localNetworkRoute, ts tailscaleBypass) map[string]any {
	c := makeSharedCompanyConfig(r, device, port)
	c["find-process-mode"] = "strict"
	// ICMP has no SOCKS5 egress. Mihomo's raw forwarding skips these rules and
	// can send an echo back into the same capture route. The pinned core drops it.
	c["tun"].(map[string]any)["disable-icmp-forwarding"] = true
	// Explicit interface binding prevents DIRECT traffic entering our own TUN.
	direct := map[string]any{"name": "OriginalNetwork", "type": "direct", "interface-name": original.Interface}
	if r.originalIPv4Only {
		direct["ip-version"] = "ipv4"
	}
	c["proxies"] = []map[string]any{
		localSOCKSProxy(r.SOCKSPort, r.Token),
		direct,
	}
	rules := []string{"IP-CIDR,127.0.0.0/8,DIRECT,no-resolve", "IP-CIDR6,::1/128,DIRECT,no-resolve", "DOMAIN-SUFFIX,local,OriginalNetwork"}
	// More-specific system routes normally bypass the TUN entirely. Preserve
	// their interfaces too for scoped sockets which nevertheless enter it.
	destinations := map[string]string{}
	proxies := c["proxies"].([]map[string]any)
	addScope := func(prefix netip.Prefix, iface string) {
		name, ok := destinations[iface]
		if !ok {
			name = fmt.Sprintf("Local%d", len(destinations))
			destinations[iface] = name
			proxies = append(proxies, map[string]any{"name": name, "type": "direct", "interface-name": iface})
		}
		kind := "IP-CIDR"
		if prefix.Addr().Is6() {
			kind = "IP-CIDR6"
		}
		rules = append(rules, kind+","+prefix.String()+","+name+",no-resolve")
	}
	// Tailscale's existing OS routes are never replaced by private catch-all rules.
	for _, p := range ts.Prefixes {
		if len(ts.Interfaces) == 1 {
			addScope(p, ts.Interfaces[0])
			continue
		}
		kind := "IP-CIDR"
		if p.Addr().Is6() {
			kind = "IP-CIDR6"
		}
		rules = append(rules, kind+","+p.String()+",REJECT,no-resolve")
	}
	for _, l := range local {
		addScope(l.Prefix, l.Interface)
	}
	if r.usesBoundGateway() {
		// Keep carrier and low service ports on the original path even if an
		// unscoped socket slips into the TUN. Peer UDP still honors app policy.
		host := "(IP-CIDR," + r.Gateway + "/32,no-resolve)"
		for _, match := range []string{"NETWORK,TCP", "DST-PORT,1-1023", fmt.Sprintf("DST-PORT,%d", r.BoundGateway.Port)} {
			rules = append(rules, "AND,("+host+",("+match+")),OriginalNetwork")
		}
	}
	for _, rule := range directDomainRules(r.DirectDomains) {
		rules = append(rules, strings.ReplaceAll(rule, ",DIRECT", ",OriginalNetwork"))
	}
	for _, value := range r.RemoteNetworks {
		p, _ := remotePrefix(value)
		kind := "IP-CIDR"
		if p.Addr().Is6() {
			kind = "IP-CIDR6"
		}
		rules = append(rules, kind+","+value+",GoConnect,no-resolve")
	}
	rules = r.ruleSet.appendRules(c, rules, "OriginalNetwork")
	target, fallback := "GoConnect", "OriginalNetwork"
	if usesManagedDNSFakeIP(r) {
		// Process attribution precedes real DNS. The pinned core resolves only
		// inside these reserved sub-rules, using that process's chosen resolver,
		// then rechecks the same address policy against a pinned real IP.
		addressRules := append([]string(nil), rules...)
		c["sub-rules"] = map[string][]string{
			nativeAddressRules: append(append([]string(nil), addressRules...), "MATCH,OriginalNetwork"),
			proxyAddressRules:  append(append([]string(nil), addressRules...), "MATCH,GoConnect"),
		}
		proxies = append(proxies,
			map[string]any{"name": "GoConnectAddressPolicy", "type": "rematch", "target-sub-rule": proxyAddressRules},
			map[string]any{"name": "OriginalAddressPolicy", "type": "rematch", "target-sub-rule": nativeAddressRules})
		target, fallback = "GoConnectAddressPolicy", "OriginalAddressPolicy"
	}
	if r.mode() == modeGlobal {
		// In global mode an unknown or unmatched process always uses the
		// protected resolver and exit, including during address rematching.
		target, fallback = fallback, target
	}
	if !r.ProbeOnly {
		// An application can reuse one UDP socket for different destinations.
		// Keep each destination's policy and company gate independently matched.
		subRules, ok := c["sub-rules"].(map[string][]string)
		if !ok {
			subRules = map[string][]string{}
		}
		subRules[udpDestinationRules] = []string{"MATCH,REJECT"} // Capability markers, never selected.
		// Share a port only after final SOCKS5 selection. The extra marker
		// permits reversible translations pinned by the protected resolver.
		if usesManagedDNSFakeIP(r) {
			subRules[udpPinnedExitRules] = []string{"MATCH,REJECT"}
		}
		subRules[udpSharedExitRules] = []string{"MATCH,REJECT"}
		c["sub-rules"] = subRules
	}
	if r.mode() == modeWhitelist {
		for _, path := range r.DirectAppPaths {
			rules = append(rules, processPathRule(path, fallback))
		}
	}
	for _, path := range r.AppPaths {
		rules = append(rules, processPathRule(path, target))
	}
	// Exact configured executables and App paths win before derived child policy.
	// The UID comes only from the authenticated service peer, not session JSON.
	if r.processOwnerUID != 0 && !r.ProbeOnly {
		if r.mode() == modeWhitelist {
			for _, path := range r.DirectAppPaths {
				if appBundleRoutingPath(path) {
					rules = append(rules, appChildRule(path, fallback, r.processOwnerUID))
				}
			}
		}
		for _, path := range r.AppPaths {
			if appBundleRoutingPath(path) {
				rules = append(rules, appChildRule(path, target, r.processOwnerUID))
			}
		}
	}
	rules = append(rules, "MATCH,"+fallback)
	c["rules"] = rules
	c["proxies"] = proxies
	// Recover a hostname for IPv4-only VPN egress and domain exceptions; never
	// decrypt TLS. Unrecoverable IP-only requests retain their destination IP.
	c["sniffer"] = map[string]any{"enable": true, "parse-pure-ip": true, "force-dns-mapping": true, "override-destination": true, "sniff": map[string]any{"HTTP": map[string]any{"ports": []string{"1-65535"}}, "TLS": map[string]any{"ports": []string{"1-65535"}}, "QUIC": map[string]any{"ports": []int{443, 8443}}}}
	configureManagedDNS(c, r, original)
	return c
}

const nativeAddressRules = "goconnect-native-addresses"
const proxyAddressRules = "goconnect-proxy-addresses"
const udpDestinationRules = "goconnect-udp-destinations"
const udpSharedExitRules = "goconnect-udp-shared-exit"
const udpPinnedExitRules = "goconnect-udp-pinned-exit"

// A scoped cached lookup may shadow the static entry in `route get`. Verify
// ownership in the routing table and forwarding interface independently.
func staticGatewayInTable(table []byte, gateway string, original originalNetwork) bool {
	address, err := netip.ParseAddr(gateway)
	if err != nil {
		return false
	}
	want := netip.PrefixFrom(address, address.BitLen())
	for _, line := range strings.Split(string(table), "\n") {
		f := strings.Fields(line)
		if len(f) < 4 || !sameRouteGateway(f[1], original.Gateway) || f[3] != original.Interface {
			continue
		}
		prefix, ok := parseRoutePrefix(f[0])
		if !ok || prefix != want {
			continue
		}
		flags := f[2]
		if strings.Contains(flags, "U") && strings.Contains(flags, "H") && strings.Contains(flags, "S") && !strings.ContainsAny(flags, "IW") {
			return true
		}
	}
	return false
}

// Compare numeric addresses while retaining the IPv6 zone as part of ownership.
func sameRouteGateway(actual, expected string) bool {
	a, err := netip.ParseAddr(actual)
	b, otherErr := netip.ParseAddr(expected)
	return err == nil && otherErr == nil && a == b
}

func physicalDefaultGatewayInTable(table []byte, original originalNetwork) bool {
	for _, line := range strings.Split(string(table), "\n") {
		f := strings.Fields(line)
		if len(f) < 4 || f[0] != "default" || f[3] != original.Interface {
			continue
		}
		// Our own scoped default can retain the old router after the physical
		// IPv6 default changes. It cannot serve as evidence of that router's health.
		flags := f[2]
		if strings.Contains(flags, "U") && strings.Contains(flags, "G") && !strings.ContainsAny(flags, "IWLY") && sameRouteGateway(f[1], original.Gateway) {
			return true
		}
	}
	return false
}

func gatewayRouteInterfaceWith(gateway string, command func(string, ...string) ([]byte, error)) (string, error) {
	b, err := command("/sbin/route", "-n", "get", "-"+gatewayTableFamily(gateway), gateway)
	return companyRouteInterface(b), err
}
func staticGatewayPresent(gateway string, original originalNetwork) bool {
	table, err := systemCommand("/usr/sbin/netstat", "-rn", "-f", gatewayTableFamily(gateway))
	return err == nil && staticGatewayInTable(table, gateway, original)
}

// Preserve command failures across the combined boolean check. Otherwise a
// command timeout is indistinguishable from a successfully observed route change.
func transparentGatewayReady(gateway string, original originalNetwork) (bool, error) {
	return transparentGatewayReadyWith(gateway, original, systemCommand)
}

func transparentGatewayReadyWith(gateway string, original originalNetwork, command func(string, ...string) ([]byte, error)) (bool, error) {
	ready, _, err := inspectTransparentGateway(gateway, original, command)
	return ready, err
}

func inspectTransparentGateway(gateway string, original originalNetwork, command func(string, ...string) ([]byte, error)) (ready, changed bool, err error) {
	family := gatewayTableFamily(gateway)
	table, err := command("/usr/sbin/netstat", "-rn", "-f", family)
	if err != nil {
		return false, false, err
	}
	if !physicalDefaultGatewayInTable(table, original) {
		// The primary IPv4 default can remain unchanged when only the IPv6
		// next hop moves. An alternate native router is positive evidence;
		// a missing pin or scoped route on its own is not.
		return false, family == "inet6" && nativeIPv6Gateway(table, original.Interface) != "", nil
	}
	if !staticGatewayInTable(table, gateway, original) {
		return false, false, nil
	}
	actual, err := gatewayRouteInterfaceWith(gateway, command)
	return err == nil && actual == original.Interface, false, err
}
func pinTransparentGateway(path string, s *transparentState, gateway string, original originalNetwork) error {
	return pinTransparentGatewayWith(path, s, gateway, original, systemCommand)
}
func pinTransparentGatewayWith(path string, s *transparentState, gateway string, original originalNetwork, command func(string, ...string) ([]byte, error)) error {
	table, err := command("/usr/sbin/netstat", "-rn", "-f", gatewayTableFamily(gateway))
	if err != nil {
		return err
	}
	if !staticGatewayInTable(table, gateway, original) {
		address := netip.MustParseAddr(gateway)
		if err := addTransparentRouteWith(path, s, transparentRoute{Prefix: netip.PrefixFrom(address, address.BitLen()).String(), Interface: original.Interface, Gateway: original.Gateway}, command); err != nil {
			return fmt.Errorf("无法固定 VPN 外层路径: %w", err)
		}
	}
	if ok, err := transparentGatewayReadyWith(gateway, original, command); !ok {
		if err != nil {
			return fmt.Errorf("VPN 网关静态绕行检查失败: %w", err)
		}
		return errors.New("VPN 网关静态绕行路由未生效")
	}
	return nil
}

func gatewayTableFamily(gateway string) string {
	if a, err := netip.ParseAddr(gateway); err == nil && a.Is6() {
		return "inet6"
	}
	return "inet"
}

func gatewayPhysicalNetwork(gateway string, original originalNetwork, command func(string, ...string) ([]byte, error)) (originalNetwork, error) {
	if gatewayTableFamily(gateway) == gatewayTableFamily(original.Gateway) {
		return original, nil
	}
	b, err := command("/sbin/route", "-n", "get", "-"+gatewayTableFamily(gateway), "-ifscope", original.Interface, "default")
	if err != nil {
		return originalNetwork{}, err
	}
	n := originalNetwork{Interface: companyRouteInterface(b)}
	for _, line := range strings.Split(string(b), "\n") {
		f := strings.Fields(line)
		if len(f) == 2 && f[0] == "gateway:" {
			n.Gateway = f[1]
		}
	}
	a, err := netip.ParseAddr(n.Gateway)
	if err != nil || n.Interface != original.Interface || a.IsUnspecified() || gatewayTableFamily(gateway) != gatewayTableFamily(n.Gateway) || (a.Zone() != "" && a.Zone() != n.Interface) {
		return originalNetwork{}, errPhysicalNetwork
	}
	return n, nil
}

func saveTransparentState(path string, s transparentState) error {
	b, e := json.Marshal(s)
	if e != nil {
		return e
	}
	if e = os.WriteFile(path+".tmp", b, 0600); e != nil {
		return e
	}
	return os.Rename(path+".tmp", path)
}
func routeFamily(prefix string) string {
	p, _ := netip.ParsePrefix(prefix)
	if p.Addr().Is6() {
		return "-inet6"
	}
	return "-inet"
}
func transparentRouteArguments(action string, r transparentRoute) []string {
	args := []string{"-n", action, routeFamily(r.Prefix)}
	if r.Scoped {
		return append(args, "-ifscope", r.Interface, "-net", r.Prefix, r.Gateway)
	}
	if r.Gateway != "" {
		prefix := netip.MustParsePrefix(r.Prefix)
		return append(args, "-host", prefix.Addr().String(), r.Gateway)
	}
	return append(args, "-net", r.Prefix, "-interface", r.Interface)
}
func scopedDefaultInTable(table []byte, original originalNetwork, gateway string) bool {
	for _, line := range strings.Split(string(table), "\n") {
		f := strings.Fields(line)
		if len(f) >= 4 && f[0] == "default" && sameRouteGateway(f[1], gateway) && f[3] == original.Interface && strings.Contains(f[2], "I") && strings.Contains(f[2], "U") {
			return true
		}
	}
	return false
}
func originalIPv6Gateway(iface string, command func(string, ...string) ([]byte, error)) (string, error) {
	table, err := command("/usr/sbin/netstat", "-rn", "-f", "inet6")
	if err != nil {
		return "", err
	}
	return nativeIPv6Gateway(table, iface), nil
}

func nativeIPv6Gateway(table []byte, iface string) string {
	for _, line := range strings.Split(string(table), "\n") {
		f := strings.Fields(line)
		if len(f) < 4 || f[0] != "default" || f[3] != iface || !strings.Contains(f[2], "U") || !strings.Contains(f[2], "G") || strings.ContainsAny(f[2], "IWLY") {
			continue
		}
		a, e := netip.ParseAddr(f[1])
		if e == nil && a.Is6() && (a.Zone() == "" || a.Zone() == iface) {
			return a.String()
		}
	}
	return ""
}
func transparentDirectRoutes(original originalNetwork, command func(string, ...string) ([]byte, error)) ([]transparentRoute, error) {
	prefix := "0.0.0.0/0"
	if gatewayTableFamily(original.Gateway) == "inet6" {
		prefix = "::/0"
	}
	routes := []transparentRoute{{Prefix: prefix, Interface: original.Interface, Gateway: original.Gateway, Scoped: true}}
	if prefix != "::/0" {
		gateway, err := originalIPv6Gateway(original.Interface, command)
		if err != nil {
			return nil, err
		}
		if gateway != "" {
			routes = append(routes, transparentRoute{Prefix: "::/0", Interface: original.Interface, Gateway: gateway, Scoped: true})
		}
	}
	return routes, nil
}
func ensureTransparentDirectRoutes(path string, state *transparentState, routes []transparentRoute, command func(string, ...string) ([]byte, error)) error {
	for _, r := range routes {
		family := "inet"
		if routeFamily(r.Prefix) == "-inet6" {
			family = "inet6"
		}
		table, err := command("/usr/sbin/netstat", "-rn", "-f", family)
		if err != nil {
			return err
		}
		if scopedDefaultInTable(table, originalNetwork{Interface: r.Interface}, r.Gateway) {
			continue
		} // preserve pre-existing system/VPN scoped routes
		if err = addTransparentRouteWith(path, state, r, command); err != nil {
			return fmt.Errorf("无法建立原网卡直连出口: %w", err)
		}
	}
	return nil
}

func addTransparentRoute(path string, s *transparentState, r transparentRoute) error {
	return addTransparentRouteWith(path, s, r, systemCommand)
}
func addTransparentRouteWith(path string, s *transparentState, r transparentRoute, command func(string, ...string) ([]byte, error)) error {
	return addTransparentRouteWithJournal(s, r, command, func(state transparentState) error { return saveTransparentState(path, state) })
}
func addTransparentRouteWithJournal(s *transparentState, r transparentRoute, command func(string, ...string) ([]byte, error), save func(transparentState) error) error {
	family := strings.TrimPrefix(routeFamily(r.Prefix), "-")
	table, err := command("/usr/sbin/netstat", "-rn", "-f", family)
	if err != nil {
		return err
	}
	if routeDestinationInTable(table, r) {
		return fmt.Errorf("路由已存在，未取得所有权: %w", syscall.EEXIST)
	}
	// Pending intents do not establish ownership; retain them after an unknown
	// or late result instead of letting recovery delete a concurrent owner's route.
	r.Pending = true
	s.Routes = append(s.Routes, r)
	if e := save(*s); e != nil {
		s.Routes = s.Routes[:len(s.Routes)-1]
		return e
	}
	args := transparentRouteArguments("add", r)
	output, e := command("/sbin/route", args...)
	// Darwin route can print a failed mutation while still exiting zero.
	if strings.Contains(string(output), ": File exists") || errors.Is(e, syscall.EEXIST) {
		s.Routes = s.Routes[:len(s.Routes)-1]
		return errors.Join(fmt.Errorf("路由冲突，未取得所有权: %w", syscall.EEXIST), save(*s))
	}
	if errors.Is(e, context.DeadlineExceeded) || diagnosticError(e).Reason == "system_timeout" {
		return e
	}
	table, queryErr := command("/usr/sbin/netstat", "-rn", "-f", family)
	if queryErr != nil {
		return errors.Join(e, queryErr)
	}
	if !ownedTransparentRouteInTable(table, r) {
		s.Routes = s.Routes[:len(s.Routes)-1]
		return errors.Join(e, errors.New("新增路由未通过精确查表验证"), save(*s))
	}
	if e != nil {
		return e
	}
	s.Routes[len(s.Routes)-1].Pending = false
	return save(*s)
}
func cleanupTransparentRoutes(path string, s *transparentState) error {
	return cleanupTransparentRoutesWith(path, s, systemCommand)
}

func cleanupTransparentRoutesWith(path string, s *transparentState, command func(string, ...string) ([]byte, error)) error {
	return cleanupTransparentRoutesWithDiagnostics(path, s, command, traceDetails)
}
func cleanupTransparentRoutesWithDiagnostics(path string, s *transparentState, command func(string, ...string) ([]byte, error), record func(string, int64, diagnosticDetails)) error {
	trace("transparent.cleanup_started", int64(len(s.Routes)))
	failure := func(reason string, index int, route transparentRoute, err error) {
		d := diagnosticError(err)
		d.Check = d.Reason
		d.Stage = "cleanup"
		d.Reason = reason
		d.RouteIndex = &index
		d.Interface = route.Interface
		d.Scoped = &route.Scoped
		if prefix, e := netip.ParsePrefix(route.Prefix); e == nil {
			d.Family = 6
			if prefix.Addr().Is4() {
				d.Family = 4
			}
			n := prefix.Bits()
			d.PrefixBits = &n
		}
		record("transparent.route_cleanup_failed", int64(index), d)
	}
	var failed []transparentRoute
	for i := len(s.Routes) - 1; i >= 0; i-- {
		r := s.Routes[i]
		if r.Pending {
			failure("route_add_incomplete", i, r, nil)
			failed = append(failed, r)
			continue
		}
		if _, e := netip.ParsePrefix(r.Prefix); e != nil {
			failure("invalid_route", i, r, e)
			return e
		}
		family := strings.TrimPrefix(routeFamily(r.Prefix), "-")
		table, e := command("/usr/sbin/netstat", "-rn", "-f", family)
		if e != nil {
			failure("read_failed", i, r, e)
			failed = append(failed, r)
			continue
		}
		if !ownedTransparentRouteInTable(table, r) {
			continue
		}
		_, e = command("/sbin/route", transparentRouteArguments("delete", r)...)
		{
			table, queryErr := command("/usr/sbin/netstat", "-rn", "-f", family)
			if queryErr != nil {
				if e != nil {
					failure("delete_failed", i, r, e)
				}
				failure("recheck_failed", i, r, queryErr)
				failed = append(failed, r)
			} else if ownedTransparentRouteInTable(table, r) {
				failure("delete_still_present", i, r, e)
				failed = append(failed, r)
			}
		}
	}
	for i, j := 0, len(failed)-1; i < j; i, j = i+1, j-1 {
		failed[i], failed[j] = failed[j], failed[i]
	}
	s.Routes = failed
	s.State = "stopped"
	if len(failed) > 0 {
		s.State = "cleanupFailed"
	}
	if e := saveTransparentState(path, *s); e != nil {
		d := diagnosticError(e)
		d.Stage = "cleanup"
		d.Reason = "journal_write_failed"
		record("transparent.cleanup_journal_failed", int64(len(failed)), d)
		return e
	}
	if len(failed) > 0 {
		trace("transparent.cleanup_failed", int64(len(failed)))
		return errors.New("路由清理未完成，已暂停新连接")
	}
	trace("transparent.cleanup_ok", 0)
	return nil
}

func transparentInterfacePrefixes() ([]netip.Prefix, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return nil, err
	}
	var prefixes []netip.Prefix
	for _, iface := range interfaces {
		addrs, err := iface.Addrs()
		if err != nil {
			return nil, err
		}
		for _, addr := range addrs {
			if p, err := netip.ParsePrefix(addr.String()); err == nil {
				prefixes = append(prefixes, p)
			}
		}
	}
	return prefixes, nil
}

func transparentIPv4Routes() ([]netip.Prefix, error) {
	table, err := systemCommand("/usr/sbin/netstat", "-rn", "-f", "inet")
	if err != nil {
		return nil, err
	}
	return transparentIPv4RoutePrefixes(string(table)), nil
}

// Conflict discovery is independent of DIRECT policy: 198.18/15 is not RFC1918,
// and a static, interface, reject or blackhole route can still consume a mapping.
// Default routes are expected and are excluded by parseRoutePrefix.
func transparentIPv4RoutePrefixes(table string) []netip.Prefix {
	lines := strings.Split(table, "\n")
	defaults := scopedCloningDefaults(lines)
	var prefixes []netip.Prefix
	for _, line := range lines {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		prefix, ok := parseRoutePrefix(fields[0])
		if !ok || !prefix.Addr().Is4() || isManagedDNSGatewayCache(prefix, fields, defaults) {
			continue
		}
		prefixes = append(prefixes, prefix)
	}
	return prefixes
}

type transparentAddressSpace struct {
	interfaces      []netip.Prefix
	routes          []netip.Prefix
	local           []localNetworkRoute
	tailscale       tailscaleBypass
	original, outer originalNetwork
}

var errManagedDNSFakeIPConflict = errors.New("按应用解析的 DNS 映射地址池与既有网络或保留路径冲突")

// Check one candidate against a single snapshot, without modifying any route.
func validateTransparentAddresses(r routeRequest, space transparentAddressSpace) error {
	reserved := []netip.Prefix{netip.MustParsePrefix(systemCaptureAddress + "/30").Masked(), netip.MustParsePrefix(systemCaptureIPv6 + "/126").Masked()}
	prefixes := append([]netip.Prefix(nil), space.interfaces...)
	for _, value := range r.RemoteNetworks {
		p, ok := remotePrefix(value)
		if !ok {
			return errors.New("invalid remote prefix")
		}
		prefixes = append(prefixes, p)
	}
	for _, p := range prefixes {
		for _, managed := range reserved {
			if managed.Overlaps(p) {
				return errors.New("本机或公司网段与隧道地址冲突，请调整后重试。")
			}
		}
	}
	if !usesManagedDNSFakeIP(r) {
		return nil
	}
	pool := r.mappingPool().Masked()
	check := func(source string, p netip.Prefix) error {
		if p.Addr().Is4In6() && p.Bits() >= 96 {
			p = netip.PrefixFrom(p.Addr().Unmap(), p.Bits()-96)
		}
		if pool.Overlaps(p) {
			return fmt.Errorf("%w（%s，%s）。", errManagedDNSFakeIPConflict, pool, source)
		}
		return nil
	}
	for _, p := range prefixes {
		if err := check("本机接口或公司网段", p); err != nil {
			return err
		}
	}
	for _, value := range r.RemoteExcluded {
		p, ok := remotePrefix(value)
		if !ok {
			return errors.New("invalid excluded prefix")
		}
		if err := check("公司排除网段", p); err != nil {
			return err
		}
	}
	for _, route := range space.local {
		if err := check("本地保留路由", route.Prefix); err != nil {
			return err
		}
	}
	for _, p := range space.routes {
		if err := check("既有 IPv4 路由", p); err != nil {
			return err
		}
	}
	for _, p := range space.tailscale.Prefixes {
		if err := check("Tailscale 保留路由", p); err != nil {
			return err
		}
	}
	for _, rule := range r.DirectDomains {
		if p, ok := directIPPrefix(rule.Domain); ok {
			if err := check("直连 IP 规则", p); err != nil {
				return err
			}
		}
	}
	if r.ruleSet != nil {
		for _, p := range r.ruleSet.networks {
			if err := check("共享直连规则", p); err != nil {
				return err
			}
		}
	}
	// These endpoints must retain their real identity. A pinned gateway host
	// route or a native DNS server inside the fake pool would bypass mapping.
	addresses := []string{r.Gateway, space.original.Gateway, space.outer.Gateway}
	for _, resolver := range r.managedDNS.resolvers {
		for _, server := range resolver.servers {
			addresses = append(addresses, server.String())
		}
	}
	if r.Company != nil {
		for _, value := range r.Company.Networks {
			p, err := netip.ParsePrefix(value)
			if err != nil {
				return errors.New("invalid company prefix")
			}
			if err := check("公司保留网段", p); err != nil {
				return err
			}
		}
		addresses = append(addresses, r.Company.GatewayIPs...)
		addresses = append(addresses, r.Company.DNSServers...)
	}
	for _, value := range addresses {
		if a, err := netip.ParseAddr(value); err == nil {
			a = a.Unmap().WithZone("")
			if err := check("网关或 DNS 地址", netip.PrefixFrom(a, a.BitLen())); err != nil {
				return err
			}
		}
	}
	return nil
}

// All new-session device/core/route/DNS operations stay in start, which cannot
// run until both interface discovery and pure address validation succeed.
func withValidatedTransparentAddresses(r routeRequest, space transparentAddressSpace, interfaces, routes func() ([]netip.Prefix, error), start func(routeRequest) error) error {
	var err error
	space.interfaces, err = interfaces()
	if err != nil {
		return err
	}
	if usesManagedDNSFakeIP(r) {
		space.routes, err = routes()
		if err != nil {
			return err
		}
		for _, pool := range managedDNSPools {
			r.fakeIPPool = pool
			err = validateTransparentAddresses(r, space)
			if errors.Is(err, errManagedDNSFakeIPConflict) {
				continue
			}
			if err != nil {
				return err
			}
			return start(r)
		}
		return fmt.Errorf("%w，所有候选网段均被占用，请调整冲突网络后重试。", errManagedDNSFakeIPConflict)
	}
	if err = validateTransparentAddresses(r, space); err != nil {
		return err
	}
	return start(r)
}

func transparentSession(ctx context.Context, path string, uid uint32, pid int) (result error) {
	exitLog := newSessionExitDiagnostics()
	defer exitLog.complete(&result)
	c, e := openControl(path)
	if e != nil {
		return e
	}
	defer c.close()
	if c.uid != uid || c.request.OwnerPID != pid || !c.request.TransparentRouting {
		return errors.New("invalid transparent owner")
	}
	c.request.processOwnerUID = uid
	c.snapshot.CaptureMode = "transparent-routes"
	c.snapshot.RoutingMode = c.request.mode()
	c.write("starting")
	defer c.finishSession(&result)
	if m := c.request.RuleSet; m != nil {
		data, _, readErr := readOwnedBounded(c.directory, "direct-rules.txt", c.uid, int64(m.Bytes))
		if readErr != nil {
			return errInvalidRuleSet
		}
		c.request.ruleSet, e = m.parse(data)
		if e != nil {
			return e
		}
	}
	exitLog.stage = "lock"
	lock, e := captureLock()
	if e != nil {
		return e
	}
	defer lock.Close()
	exitLog.stage = "recovery"
	if e = recoverAbandonedSessions(); e != nil {
		return e
	}
	r := c.request
	if !r.ProbeOnly {
		exitLog.stage = "dns_snapshot"
		r.managedDNS, e = discoverManagedDNS()
		if e != nil {
			return e
		}
		c.request.managedDNS = r.managedDNS
	}
	exitLog.stage = "apps"
	if _, e = prepareLiveApps(r.AppPaths, false); e != nil {
		return e
	}
	exitLog.stage = "network"
	original, e := originalPhysicalNetwork(r.ProbeOnly)
	if e != nil {
		return e
	}
	outerOriginal := original
	if !r.ProbeOnly {
		outerOriginal, e = gatewayPhysicalNetwork(r.Gateway, original, systemCommand)
		if e != nil {
			return e
		}
	}
	exitLog.stage = "local"
	local, e := discoverLocalNetworks()
	if e != nil {
		return e
	}
	exitLog.stage = "tailscale"
	ts, e := discoverTailscale()
	if e != nil {
		return e
	}
	exitLog.stage = "company"
	if len(r.RemoteNetworks) > 0 {
		if _, e = companyPlan(r.RemoteNetworks, local, ts); e != nil {
			return e
		}
		if e = validateCompanyGateway(r.RemoteNetworks, netip.MustParseAddr(r.Gateway)); e != nil {
			return e
		}
	}
	exitLog.stage = "address"
	space := transparentAddressSpace{local: local, tailscale: ts, original: original, outer: outerOriginal}
	return withValidatedTransparentAddresses(r, space, transparentInterfacePrefixes, transparentIPv4Routes, func(selected routeRequest) error {
		c.request = selected
		if selected.fakeIPPool.IsValid() {
			c.snapshot.FakeIPPool = selected.fakeIPPool.Masked().String()
		}
		exitLog.stage = "device"
		device, e := chooseDevice()
		if e != nil {
			return e
		}
		exitLog.stage = "port"
		port, e := freePort()
		if e != nil {
			return e
		}
		exitLog.stage = "runtime"
		runtime, e := runtimePath()
		if e != nil {
			return e
		}
		if e = secureRootPath(filepath.Join(runtime, "bin/mihomo"), false); e != nil {
			return e
		}
		exitLog.stage = "journal"
		state := transparentState{Device: device, State: "starting"}
		dir, e := initializeSessionDirectory(serviceRunDirectory, "transparent-", func(path string) error { return saveTransparentState(path, state) })
		if e != nil {
			return e
		}
		statePath := filepath.Join(dir, "state.json")
		connection := transparentConnection{control: c, port: port, original: original, outer: outerOriginal, device: device, statePath: statePath, state: &state, runtime: runtime, local: local, tails: ts, exitLog: exitLog, ops: defaultTransparentRuntime()}
		return connection.run(ctx)
	})
}
