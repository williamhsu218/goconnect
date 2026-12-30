package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"net/url"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// Disjoint candidates stay inside 198.18/15. Keep 198.19.224/19 free for
// GoConnect's own TUN addresses. Only the service may choose a pool, once per
// session. A company access reload reuses the selection.
const managedDNSFakeIPRange = "198.18.0.1/16"

var managedDNSPools = [...]netip.Prefix{
	netip.MustParsePrefix(managedDNSFakeIPRange),
	netip.MustParsePrefix("198.19.0.1/17"),
	netip.MustParsePrefix("198.19.128.1/18"),
	netip.MustParsePrefix("198.19.192.1/19"),
}

func (r routeRequest) mappingPool() netip.Prefix {
	if r.fakeIPPool.IsValid() {
		return r.fakeIPPool
	}
	return managedDNSPools[0]
}

func reservedMappingAddress(a netip.Addr) bool {
	for _, pool := range managedDNSPools {
		if pool.Contains(a) {
			return true
		}
	}
	return false
}

func usesManagedDNSFakeIP(r routeRequest) bool {
	// In global mode AppPaths lists the exceptions. Resolve public names only
	// after identifying the actual socket, never the shared system resolver.
	return r.managedDNS != nil && !r.ProbeOnly && (r.mode() == modeWhitelist ||
		(r.mode() == modeGlobal && r.DirectAppDNS && len(r.AppPaths) > 0))
}

type nativeResolver struct {
	domain, iface string
	searchDomains []string
	servers       []netip.Addr
	port, order   int
	scoped        bool
}

type managedDNSPlan struct {
	port      uint16
	resolvers []nativeResolver
}

// Preserve resolver domains, ports and IPv6 zones. Flattening scoped/private
// resolvers into the default list would send public names to corporate DNS.
func parseNativeResolvers(data string) ([]nativeResolver, error) {
	var result []nativeResolver
	var current *nativeResolver
	scoped := false
	for _, line := range strings.Split(data, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "DNS configuration") {
			scoped = strings.Contains(line, "scoped") || strings.Contains(line, "service-specific")
			current = nil
		} else if strings.HasPrefix(line, "resolver #") {
			result = append(result, nativeResolver{port: 53, order: 200000, scoped: scoped})
			current = &result[len(result)-1]
		} else if current != nil {
			key, value, ok := strings.Cut(line, ":")
			if !ok {
				continue
			}
			key, value = strings.TrimSpace(key), strings.TrimSpace(value)
			switch {
			case strings.HasPrefix(key, "nameserver["):
				a, err := netip.ParseAddr(value)
				if err != nil || a.IsUnspecified() || a.IsMulticast() {
					return nil, errors.New("invalid DNS server")
				}
				current.servers = append(current.servers, a.Unmap())
			case key == "domain":
				current.domain = strings.TrimSuffix(strings.ToLower(value), ".")
			case strings.HasPrefix(key, "search domain["):
				domain := strings.TrimSuffix(strings.ToLower(value), ".")
				if validDirectDomain(domain) && strings.Contains(domain, ".") {
					current.searchDomains = append(current.searchDomains, domain)
				}
			case key == "port":
				port, err := strconv.Atoi(value)
				if err != nil || port < 1 || port > 65535 {
					return nil, errors.New("invalid DNS port")
				}
				current.port = port
			case key == "order":
				order, err := strconv.Atoi(value)
				if err != nil || order < 0 {
					return nil, errors.New("invalid DNS order")
				}
				current.order = order
			case key == "if_index":
				start, end := strings.Index(value, "("), strings.Index(value, ")")
				if start >= 0 && end > start {
					current.iface = value[start+1 : end]
				}
			}
		}
	}
	if len(result) > 128 {
		return nil, errors.New("too many DNS resolvers")
	}
	return result, nil
}

func (r nativeResolver) upstreams(fallbackInterface string) []string {
	var result []string
	for _, a := range r.servers {
		iface := r.iface
		if iface == "" {
			iface = fallbackInterface
		}
		if a.IsLoopback() {
			iface = ""
		}
		if a.Is6() && a.IsLinkLocalUnicast() && a.Zone() == "" {
			a = a.WithZone(iface)
		}
		u := url.URL{Scheme: "udp", Host: net.JoinHostPort(a.String(), strconv.Itoa(r.port))}
		endpoint := u.String()
		if iface != "" {
			endpoint += "#" + iface
		}
		result = append(result, endpoint)
	}
	return result
}

func (r nativeResolver) preferredForZone(zone string, previous nativeResolver) bool {
	// A DHCP search suffix can coincide with a supplemental resolver.
	// Use search order only between candidates with the same specificity.
	if (r.domain == zone) != (previous.domain == zone) {
		return r.domain == zone
	}
	return r.order < previous.order || (r.order == previous.order && previous.scoped && !r.scoped)
}

func (p managedDNSPlan) defaultResolver() (nativeResolver, error) {
	var selected *nativeResolver
	for i := range p.resolvers {
		r := &p.resolvers[i]
		if r.domain == "" && !r.scoped && len(r.servers) > 0 && (selected == nil || r.order < selected.order) {
			selected = r
		}
	}
	if selected == nil {
		return nativeResolver{}, errors.New("未找到原网络 DNS，未接管系统解析")
	}
	return *selected, nil
}

func discoverManagedDNS() (*managedDNSPlan, error) {
	data, err := systemCommand("/usr/sbin/scutil", "--dns")
	if err != nil {
		return nil, err
	}
	resolvers, err := parseNativeResolvers(string(data))
	if err != nil {
		return nil, err
	}
	p := &managedDNSPlan{resolvers: resolvers}
	if _, err = p.defaultResolver(); err != nil {
		return nil, err
	}
	// Reserve/check both protocols. The core must bind and answer before the
	// system resolver is installed; a race for this port fails closed at startup.
	tcp, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	defer tcp.Close()
	p.port = uint16(tcp.Addr().(*net.TCPAddr).Port)
	udp, err := net.ListenPacket("udp4", tcp.Addr().String())
	if err != nil {
		return nil, err
	}
	udp.Close()
	return p, nil
}

func configureManagedDNS(config map[string]any, r routeRequest, original originalNetwork) {
	p := r.managedDNS
	if p == nil {
		return
	}
	base, _ := p.defaultResolver() // Discovery validates this before starting the core.
	direct := base.upstreams(original.Interface)
	policy := map[string]any{}
	// System mDNS and more-specific supplemental resolvers retain priority in
	// macOS. These policies also preserve private queries received by the TUN.
	nativeZones := []string{"local", "lan", "home.arpa", "internal", "in-addr.arpa", "ip6.arpa"}
	for _, domain := range nativeZones {
		policy["+."+domain] = direct
	}
	// A single-label hostname is a local name, never a public lookup.
	policy["*"] = direct
	privateResolvers := map[string]nativeResolver{}
	for _, resolver := range p.resolvers {
		// DHCP search suffixes are explicit native DNS context too. Preserve
		// those private names without probing arbitrary public/AI names locally.
		for _, domain := range append([]string{resolver.domain}, resolver.searchDomains...) {
			if domain == "" || len(resolver.servers) == 0 || !validDirectDomain(domain) {
				continue
			}
			previous, exists := privateResolvers[domain]
			if !exists || resolver.preferredForZone(domain, previous) {
				privateResolvers[domain] = resolver
			}
		}
	}
	for domain, resolver := range privateResolvers {
		policy["+."+domain] = resolver.upstreams(original.Interface)
	}
	if r.Company != nil {
		nativeZones = append(nativeZones, r.Company.Domains...)
	}
	// The listener is shared by all apps. Filter only explicit direct domains;
	// the selected outbound enforces IPv4 for process-based direct traffic.
	ipv4Direct := direct
	if r.originalIPv4Only {
		ipv4Direct = make([]string, len(direct))
		for i, endpoint := range direct {
			separator := "#"
			if strings.Contains(endpoint, "#") {
				separator = "&"
			}
			ipv4Direct[i] = endpoint + separator + "disable-ipv6=true"
		}
	}
	for _, rule := range r.DirectDomains {
		// A more specific exact/suffix entry wins over "+.zone" in the
		// core. Leave the whole private zone to its assigned resolver,
		// even if an explicit traffic exception names just one host.
		if _, ip := directIPPrefix(rule.Domain); ip || hasPrivateResolver(rule.Domain, privateResolvers) {
			continue
		}
		key := rule.Domain
		if rule.IncludeSubdomains {
			key = "+." + key
		}
		if r.originalIPv4Only && !slices.ContainsFunc(nativeZones, func(zone string) bool {
			return rule.Domain == zone || strings.HasSuffix(rule.Domain, "."+zone)
		}) {
			policy[key] = ipv4Direct
		} else {
			policy[key] = direct
		}
	}
	if r.ruleSet != nil && len(r.ruleSet.domains) > 0 {
		// Explicit "+.zone" resolver policies sort before the rule-set
		// matcher in the JSON configuration and keep their own upstream.
		// Fake-IP filtering below consumes the same provider key.
		policy["rule-set:"+directDomainsProvider] = ipv4Direct
	}
	proxied := []string{"https://1.1.1.1/dns-query#GoConnect", "https://8.8.8.8/dns-query#GoConnect"}
	config["dns"] = map[string]any{
		"enable": true, "listen": net.JoinHostPort("127.0.0.1", strconv.Itoa(int(p.port))),
		"ipv6": true, "enhanced-mode": "normal", "prefer-h3": false,
		"use-hosts": true, "use-system-hosts": true,
		"nameserver": proxied, "nameserver-policy": policy,
		"default-nameserver": direct, "proxy-server-nameserver": direct,
		// Excluded apps still use the domain policy. Never re-resolve protected
		// public names with system DNS when their socket selects OriginalNetwork.
		"direct-nameserver": proxied, "direct-nameserver-follow-policy": true,
	}
	if usesManagedDNSFakeIP(r) {
		// A system lookup comes from the shared OS resolver, before the core
		// knows which application's connection will consume it. Return a local
		// mapping; defer upstream resolution until process-based routing picks
		// GoConnect or OriginalNetwork. Never resolve every app through DoH just
		// because a few applications are on the proxy list.
		dns := config["dns"].(map[string]any)
		dns["enhanced-mode"] = "fake-ip"
		dns["fake-ip-range"] = r.mappingPool().String()
		// ULA fake AAAA records make public websites look like LAN devices to
		// browsers' Local Network Access checks. Keep IPv6 enabled, but leave
		// only the synthetic IPv6 pool empty: the core returns NODATA without
		// querying upstream for deferred public AAAA requests. Filtered native
		// zones still receive real AAAA answers, and the chosen outbound can
		// resolve/dial IPv6 using the hostname recovered from the IPv4 mapping.
		dns["fake-ip-range6"] = ""
		dns["direct-nameserver"] = direct
		// Local discovery, explicit exceptions and pre-existing supplemental
		// zones still need real answers and their own original resolver.
		filters := []string{"*"}
		for domain := range policy {
			if domain != "*" {
				filters = append(filters, domain)
			}
		}
		sort.Strings(filters)
		dns["fake-ip-filter"] = filters
	}
	config["hosts"] = map[string]any{"goconnect-dns-ready.invalid": "127.0.0.1"}
	// System lookups reach the loopback listener directly. Do not hijack every
	// port-53 packet: explicitly addressed corporate/private DNS must retain its
	// existing route and destination. Application-owned encrypted DNS is outside
	// this native resolver policy and follows the application's traffic routing.
}

func hasPrivateResolver(name string, resolvers map[string]nativeResolver) bool {
	for name != "" {
		if _, ok := resolvers[name]; ok {
			return true
		}
		_, name, _ = strings.Cut(name, ".")
	}
	return false
}

func managedDNSReady(port uint16) error {
	return verifyManagedDNSAnswer(port, "goconnect-dns-ready.invalid.", [4]byte{127, 0, 0, 1})
}

func verifyManagedDNSAnswer(port uint16, hostname string, want [4]byte) error {
	name, err := dnsmessage.NewName(hostname)
	if err != nil {
		return err
	}
	q := dnsmessage.Message{Header: dnsmessage.Header{ID: 0x4743, RecursionDesired: true}, Questions: []dnsmessage.Question{{Name: name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET}}}
	wire, _ := q.Pack()
	for _, network := range []string{"udp4", "tcp4"} {
		conn, err := net.DialTimeout(network, net.JoinHostPort("127.0.0.1", strconv.Itoa(int(port))), time.Second)
		if err != nil {
			return err
		}
		conn.SetDeadline(time.Now().Add(time.Second))
		request := wire
		if network == "tcp4" {
			request = append(binary.BigEndian.AppendUint16(nil, uint16(len(wire))), wire...)
		}
		_, err = conn.Write(request)
		var response []byte
		if err == nil {
			if network == "tcp4" {
				header := make([]byte, 2)
				_, err = io.ReadFull(conn, header)
				if err == nil {
					response = make([]byte, binary.BigEndian.Uint16(header))
					_, err = io.ReadFull(conn, response)
				}
			} else {
				response = make([]byte, 4096)
				var n int
				n, err = conn.Read(response)
				response = response[:n]
			}
		}
		conn.Close()
		if err != nil {
			return err
		}
		var answer dnsmessage.Message
		if answer.Unpack(response) != nil || !answer.Response || answer.ID != q.ID || answer.RCode != dnsmessage.RCodeSuccess || len(answer.Questions) != 1 || answer.Questions[0] != q.Questions[0] || len(answer.Answers) != 1 {
			return errors.New("本机 DNS 未通过启动验证")
		}
		if a, ok := answer.Answers[0].Body.(*dnsmessage.AResource); !ok || a.A != want {
			return errors.New("本机 DNS 回应不匹配")
		}
	}
	return nil
}

// The caller closes any returned lease, including on failed publication.
func installManagedDNS(p *managedDNSPlan, checkSession func() error) (managedDNSLease, error) {
	if err := managedDNSReady(p.port); err != nil {
		return nil, fmt.Errorf("DNS 接管前验证失败: %w", err)
	}
	if err := checkSession(); err != nil {
		return nil, err
	}
	lease, err := acquireManagedDNS(p.port, "")
	if err != nil {
		return nil, err
	}
	return lease, waitManagedDNS(p.port, "", true)
}

// Store acceptance alone is insufficient: wait until macOS publishes the
// resolver actually used by native lookup clients.
func waitManagedDNS(port uint16, scope string, present bool) error {
	for i := 0; i < 20; i++ {
		data, err := systemCommand("/usr/sbin/scutil", "--dns")
		if err != nil {
			return err
		}
		resolvers, err := parseNativeResolvers(string(data))
		if err != nil {
			return err
		}
		found := false
		for _, resolver := range resolvers {
			if !resolver.scoped && resolver.domain == scope && resolver.port == int(port) && len(resolver.servers) == 1 && resolver.servers[0] == netip.MustParseAddr("127.0.0.1") {
				found = true
			}
		}
		if present && scope == "" && found {
			selected, e := (managedDNSPlan{resolvers: resolvers}).defaultResolver()
			found = e == nil && selected.port == int(port) && len(selected.servers) == 1 && selected.servers[0] == netip.MustParseAddr("127.0.0.1")
		}
		if found == present {
			return nil
		}
		time.Sleep(100 * time.Millisecond)
	}
	return errors.New("系统未确认 DNS 接管状态")
}
