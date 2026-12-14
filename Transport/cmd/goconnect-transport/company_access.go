package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"time"
)

// The app may select an exit, never submit new destinations to a live worker.
// An exception identifies one covered entry and the exact address/mask confirmed
// for this session. The helper checks it against the actual attached interface.
type companyLocalApproval struct {
	Network   string `json:"network"`
	Interface string `json:"interface"`
	Address   string `json:"address"`
}

const (
	companyOff    = "off"
	companyDirect = "direct"
	companyVPN    = "vpn"
)

type companyAccessPlan struct {
	mode       string
	request    routeRequest
	vpn        []string
	local      []companyLocalApproval
	suppressed int
}

func (p *companyReservation) mode() string {
	if p.AccessMode == "" { // Legacy reservations were VPN-only.
		return companyVPN
	}
	return p.AccessMode
}

func physicalCompanyAddresses(iface string) ([]netip.Prefix, error) {
	nic, err := net.InterfaceByName(iface)
	if err != nil || !physicalInterface.MatchString(iface) || nic.Flags&net.FlagUp == 0 || nic.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 {
		return nil, errors.New("公司网络接口不可用")
	}
	addrs, err := nic.Addrs()
	if err != nil {
		return nil, err
	}
	var found []netip.Prefix
	for _, addr := range addrs {
		if p, err := netip.ParsePrefix(addr.String()); err == nil && p.Addr().Is4() && p.Bits() > 0 {
			found = append(found, p)
		}
	}
	return found, nil
}

func approvedCompanyScopes(p *companyReservation, original originalNetwork, local []localNetworkRoute, ts tailscaleBypass, attached []netip.Prefix) ([]string, error) {
	var vpn []string
	for _, scope := range p.Networks {
		q, err := netip.ParsePrefix(scope)
		if err != nil || !q.Addr().Is4() || q != q.Masked() {
			return nil, errors.New("公司网段无效")
		}
		approved := false
		for _, x := range p.LocalApprovals {
			if x.Network != scope {
				continue
			}
			addr, err := netip.ParsePrefix(x.Address)
			if err != nil || approved || x.Interface != original.Interface || !physicalInterface.MatchString(x.Interface) ||
				!slices.Contains(attached, addr) || addr.Bits() <= 0 || addr.Bits() > q.Bits() || !addr.Contains(q.Addr()) ||
				!slices.Contains(local, localNetworkRoute{Interface: x.Interface, Prefix: addr.Masked()}) {
				return nil, errors.New("本次直连授权与当前物理网络不符，请重新确认")
			}
			for _, l := range local {
				if q.Overlaps(l.Prefix) && (l.Interface != x.Interface || l.Prefix.Bits() > addr.Bits() || !l.Prefix.Contains(q.Addr())) {
					return nil, errors.New("存在其他重叠的本地路由，请缩小公司范围")
				}
			}
			for _, t := range ts.Prefixes {
				if q.Overlaps(t) {
					return nil, errors.New("公司网段与 Tailscale 路由重叠")
				}
			}
			approved = true
		}
		if !approved {
			vpn = append(vpn, scope)
		}
	}
	if len(p.Networks)-len(vpn) != len(p.LocalApprovals) || len(vpn) == 0 {
		return nil, errors.New("请至少保留一个由副 VPN 接管的网段，或选择公司内网直连")
	}
	if _, err := companyPlan(vpn, local, ts); err != nil {
		return nil, err
	}
	return vpn, nil
}

// Narrower direct exceptions can be shadowed without changing the user's
// configuration. A broader rule also describes unrelated destinations.
func companyDirectRules(p *companyReservation, input []domainRule) ([]domainRule, int, error) {
	rules := make([]domainRule, 0, len(input)+len(p.Domains)+len(p.Networks))
	for _, d := range input {
		covered := false
		if a, ok := directIPPrefix(d.Domain); ok {
			for _, n := range p.Networks {
				q, err := netip.ParsePrefix(n)
				if err != nil {
					return nil, 0, err
				}
				if !q.Overlaps(a) {
					continue
				}
				if q.Bits() > a.Bits() {
					if p.mode() == companyVPN {
						return nil, 0, errors.New("直连网段比公司范围更大，请先拆分直连规则")
					}
					continue
				}
				covered = true
			}
		} else {
			for _, s := range p.Domains {
				if !directDomainOverlap(s, d) {
					continue
				}
				if d.Domain != s && !strings.HasSuffix(d.Domain, "."+s) {
					if p.mode() == companyVPN {
						return nil, 0, errors.New("直连域名覆盖公司范围之外的域名，请先缩小范围")
					}
					continue
				}
				covered = true
			}
		}
		if !covered {
			rules = append(rules, d)
		}
	}
	n := len(input) - len(rules)
	if p.mode() == companyDirect {
		for _, v := range p.Networks {
			rules = append(rules, domainRule{Domain: v})
		}
		for _, v := range p.Domains {
			rules = append(rules, domainRule{Domain: v, IncludeSubdomains: true})
		}
	}
	return rules, n, nil
}

func planCompanyAccess(r routeRequest, original originalNetwork, local []localNetworkRoute, ts tailscaleBypass, attached []netip.Prefix) (companyAccessPlan, error) {
	if r.Company == nil || !r.TransparentRouting || r.ProbeOnly || len(r.RemoteNetworks) != 0 {
		return companyAccessPlan{}, errors.New("invalid company session")
	}
	p := r.Company
	plan := companyAccessPlan{request: r, mode: p.mode()}
	if err := p.validate(); err != nil {
		return plan, err
	}
	if p.AccessMode == "" {
		// Old clients do not know how to display a shadowed direct rule.
		plan.vpn = p.Networks
		return plan, validateCompanyReservation(r, local, ts)
	}
	if plan.mode == companyOff {
		plan.request.Company = nil
		return plan, nil
	}
	var err error
	plan.request.DirectDomains, plan.suppressed, err = companyDirectRules(p, r.DirectDomains)
	if err != nil {
		return plan, err
	}
	if plan.mode == companyDirect {
		plan.request.Company = nil
		return plan, nil
	}
	plan.vpn, err = approvedCompanyScopes(p, original, local, ts, attached)
	if err != nil {
		return plan, err
	}
	plan.local = slices.Clone(p.LocalApprovals)
	// Keep the full approved list for DNS answer checks, gateway protection
	// and conflicts. Only the remaining networks may be sent to AnyConnect.
	if err = validateCompanyScopes(plan.request); err != nil {
		return plan, err
	}
	return plan, nil
}

func (g *companyGate) vpnScopes() []string {
	if g.access.mode != "" {
		return g.access.vpn
	}
	return g.reservation.Networks
}

func localCompanyAddress(entries []companyLocalApproval, address netip.Addr) (companyLocalApproval, bool) {
	for _, entry := range entries {
		if p, err := netip.ParsePrefix(entry.Network); err == nil && p.Contains(address) {
			return entry, true
		}
	}
	return companyLocalApproval{}, false
}

// A scoped hostname may resolve to an explicitly approved LAN address. Never
// send that address to the VPN backend, or retry another exit on dial failure.
func dialApprovedLocal(ctx context.Context, x companyLocalApproval, ip netip.Addr, port string) (net.Conn, error) {
	if !ip.Is4() || !ip.IsPrivate() {
		return nil, errors.New("invalid local company address")
	}
	current, err := physicalCompanyAddresses(x.Interface)
	prefix, parseErr := netip.ParsePrefix(x.Address)
	if err != nil || parseErr != nil || !slices.Contains(current, prefix) || !prefix.Contains(ip) {
		return nil, errors.New("local company authorization expired")
	}
	nic, err := net.InterfaceByName(x.Interface)
	if err != nil {
		return nil, err
	}
	d := physicalSocketDialer(nic.Index, false)
	d.Timeout = 10 * time.Second
	return d.DialContext(ctx, "tcp4", net.JoinHostPort(ip.String(), port))
}

func (g *companyGate) publishAccess(plan companyAccessPlan) {
	g.access = plan
	g.state.AccessMode = plan.mode
	g.state.Suppressed = plan.suppressed
	g.state.LocalApprovals = plan.local
	g.state.State = "blocked"
	g.state.ProxyPort, g.state.ProxyToken = 0, ""
	if plan.mode != companyVPN {
		g.state.State = plan.mode
	} else if g.outer != nil {
		g.state.ProxyPort, g.state.ProxyToken = g.outer.Port, g.token
	}
	g.state.Message = ""
	g.state.Generation = ""
}

// Invoked by the serial control loop. Never hold the backend lock across DNS
// publication or core I/O. Acknowledgements are scoped to one request UUID.
func (g *companyGate) switchAccess(cmd companyCommand) {
	g.mu.Lock()
	if cmd.Action != "access" || g.changeAccess == nil || cmd.ExpectedRevision != g.state.Revision || !canonicalCompanyGeneration(cmd.Generation) ||
		cmd.Generation == g.state.AccessRequest || cmd.Backend != nil || g.active != nil || g.prepared != nil ||
		(cmd.AccessMode != companyOff && cmd.AccessMode != companyDirect && cmd.AccessMode != companyVPN) {
		g.mu.Unlock()
		return
	}
	g.mu.Unlock()
	next, err := g.changeAccess(cmd)
	g.mu.Lock()
	defer g.mu.Unlock()
	g.state.Revision++
	g.state.AccessRequest = cmd.Generation
	g.state.AccessError = ""
	if err != nil {
		g.state.AccessError = "访问方式未更改，请检查公司网段、直连规则和本地网络。"
		var reason *companyAccessConflict
		if errors.As(err, &reason) {
			g.state.AccessError = reason.Error()
		}
		return
	}
	g.publishAccess(next)
}

type companyAccessConflict struct{ error }

func (c *transparentConnection) companyPlanFor(r routeRequest) (companyAccessPlan, error) {
	var attached []netip.Prefix
	var err error
	if len(r.Company.LocalApprovals) > 0 {
		attached, err = physicalCompanyAddresses(c.original.Interface)
		if err != nil {
			return companyAccessPlan{}, err
		}
	}
	return planCompanyAccess(r, c.original, c.local, c.tails, attached)
}

func (c *transparentConnection) companyConfig(plan companyAccessPlan, g *companyGate) map[string]any {
	config := makeTransparentConfig(plan.request, c.device, c.port, c.original, c.local, c.tails)
	switch plan.mode {
	case companyVPN:
		g.configureScopes(config, plan.vpn)
	case companyDirect:
		// A hostname sniffed from an IP-only connection must not change the
		// selected path or undo an explicit company address exception.
		config["sniffer"].(map[string]any)["skip-dst-address"] = g.reservation.Networks
	}
	return config
}

// Revalidate the live kernel tables as well as the immutable primary plan.
// Never grant a new exception to a prefix learned after the session began.
func (c *transparentConnection) verifyCompanyNetwork(plan companyAccessPlan) error {
	if plan.mode != companyVPN {
		return nil
	}
	lan, err := discoverLocalNetworks()
	if err != nil {
		return err
	}
	ts, err := discoverTailscale()
	if err != nil {
		return err
	}
	live := *c
	live.local, live.tails = lan, ts
	_, err = live.companyPlanFor(plan.request)
	return err
}

func (g *companyGate) localApprovalsIntact(iface string) bool {
	if len(g.access.local) == 0 {
		return true
	}
	current, err := physicalCompanyAddresses(iface)
	if err != nil {
		return false
	}
	for _, entry := range g.access.local {
		p, err := netip.ParsePrefix(entry.Address)
		if err != nil || entry.Interface != iface || !slices.Contains(current, p) {
			return false
		}
	}
	return true
}
