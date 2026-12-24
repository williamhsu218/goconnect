package main

// Explicit proxy ingress. This path must never create a TUN, inspect application
// sockets, or modify PF, system DNS, or system proxy settings.
import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"goconnect.local/transport/internal/company"
)

type localCompanyScope struct {
	Mode     string   `json:"mode"`
	Networks []string `json:"networks"`
	Domains  []string `json:"domains"`
}

type proxyFrontRequest struct {
	Company       *localCompanyScope `json:"company,omitempty"`
	RuleSet       *ruleSetManifest   `json:"ruleSet,omitempty"`
	ruleSet       *directRuleSet
	Port          uint16       `json:"port"`
	Token         string       `json:"token"`
	Password      string       `json:"password"`
	DirectDomains []domainRule `json:"directDomains"`
}

func (r proxyFrontRequest) validate() error {
	if s := r.Company; s != nil {
		if s.Mode != companyDirect && s.Mode != companyVPN {
			return errors.New("invalid local proxy company mode")
		}
		if _, err := company.NewPolicy(company.Policy{Networks: s.Networks, Domains: s.Domains}); err != nil {
			return errors.New("invalid local proxy company scope")
		}
		for _, domain := range s.Domains {
			if !validDirectDomain(domain) {
				return errors.New("invalid local proxy company domain")
			}
		}
	}
	if r.RuleSet != nil && !r.RuleSet.valid() {
		return errInvalidRuleSet
	}
	if r.Port == 0 || !validCompanyProxyToken(r.Token) || !validCompanyProxyToken(r.Password) || r.Password == r.Token || len(r.DirectDomains) > maxDirectRules {
		return errors.New("invalid proxy configuration")
	}
	for _, rule := range r.DirectDomains {
		if _, ok := directIPPrefix(rule.Domain); !ok && !validDirectDomain(rule.Domain) {
			return errors.New("invalid direct rule")
		}
	}
	return nil
}

// Named listeners can disable UDP and let the kernel select the port
// without a gap between probing and binding.
func tcpProxyListener(name, kind, password string) []map[string]any {
	return []map[string]any{{
		"name": name, "type": kind, "listen": "127.0.0.1", "port": "0", "udp": false,
		"users": []map[string]string{{"username": "goconnect", "password": password}},
	}}
}

func makeProxyFrontConfig(r proxyFrontRequest, local []localNetworkRoute) map[string]any {
	rules := []string{"DOMAIN,localhost,DIRECT", "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve", "IP-CIDR6,::1/128,DIRECT,no-resolve", "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve", "IP-CIDR6,fe80::/10,DIRECT,no-resolve", "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve", "IP-CIDR6,fd7a:115c:a1e0::/48,DIRECT,no-resolve", "DOMAIN-SUFFIX,local,DIRECT"}
	// No secondary VPN exists in explicit mode. Keep its destinations
	// out of both the public proxy and any broader direct rules.
	if s := r.Company; s != nil {
		target := "REJECT"
		if s.Mode == companyDirect {
			target = "DIRECT"
		}
		for _, domain := range s.Domains {
			rules = append(rules, "DOMAIN-SUFFIX,"+domain+","+target)
		}
		for _, prefix := range s.Networks {
			rules = append(rules, "IP-CIDR,"+prefix+","+target+",no-resolve")
		}
	}
	for _, route := range local {
		kind := "IP-CIDR6"
		if route.Prefix.Addr().Is4() {
			kind = "IP-CIDR"
		}
		rules = append(rules, kind+","+route.Prefix.String()+",DIRECT,no-resolve")
	}
	rules = append(rules, directDomainRules(r.DirectDomains)...)
	cfg := map[string]any{
		// A named TCP listener supports both HTTP and SOCKS5. A legacy
		// mixed-port would also expose a datagram socket without this login.
		"listeners":    tcpProxyListener("GoConnectLocal", "mixed", r.Password),
		"bind-address": "127.0.0.1", "allow-lan": false,
		"mode": "rule", "log-level": "info", "find-process-mode": "off", "ipv6": true,
		"geo-auto-update": false, "dns": map[string]any{"enable": false},
		"tun": map[string]any{"enable": false}, "sniffer": map[string]any{"enable": false},
		"profile": map[string]any{"store-selected": false, "store-fake-ip": false},
		"proxies": []map[string]any{localSOCKSProxy(r.Port, r.Token)},
	}
	rules = r.ruleSet.appendRules(cfg, rules, "DIRECT")
	cfg["rules"] = append(rules, "MATCH,GoConnect")
	return cfg
}

// SIGKILL does not guarantee that a process stuck inside the kernel can exit.
// Never synchronously wait forever on the session's control path.
func stopChild(cmd *exec.Cmd, done <-chan error) error {
	if cmd.Process == nil {
		return nil
	}
	grouped := cmd.SysProcAttr != nil && cmd.SysProcAttr.Setpgid
	signal := func(sig syscall.Signal) {
		if grouped {
			_ = syscall.Kill(-cmd.Process.Pid, sig)
		} else {
			_ = cmd.Process.Signal(sig)
		}
	}
	exited := false
	select {
	case <-done:
		exited = true
	default:
	}
	if !exited {
		signal(syscall.SIGINT)
		select {
		case <-done:
			exited = true
		case <-time.After(2 * time.Second):
		}
	}
	// A shell hook can outlive OpenConnect after a signal. Stop the entire owned
	// group before route cleanup, even when its leader has already exited.
	if grouped || !exited {
		signal(syscall.SIGKILL)
	}
	if !exited {
		select {
		case <-done:
			exited = true
		case <-time.After(2 * time.Second):
		}
	}
	groupGone := !grouped
	if grouped {
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if errors.Is(syscall.Kill(-cmd.Process.Pid, 0), syscall.ESRCH) {
				groupGone = true
				break
			}
			time.Sleep(25 * time.Millisecond)
		}
	}
	if exited && groupGone {
		return nil
	}
	emit(map[string]any{"event": "quarantined"})
	return errors.New("子进程无法退出，已停止等待；请保留诊断记录，不要反复重连。")
}

func proxyFrontSession(parent context.Context) (result error) {
	defer func() {
		if result != nil {
			fail("本机代理入口已停止，请查看诊断后重新连接。")
		}
	}()
	reader := bufio.NewReaderSize(os.Stdin, 65538)
	line, err := reader.ReadSlice('\n')
	if err != nil || len(line) > 65537 {
		return errors.New("invalid proxy input size")
	}
	var r proxyFrontRequest
	if json.Unmarshal(line, &r) != nil {
		return errors.New("invalid input")
	}
	if err = r.validate(); err != nil {
		return err
	}
	if m := r.RuleSet; m != nil {
		data := make([]byte, m.Bytes)
		if _, err = io.ReadFull(reader, data); err != nil {
			return errInvalidRuleSet
		}
		r.ruleSet, err = m.parse(data)
		if err != nil {
			return err
		}
	}
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	go func() { _, _ = io.Copy(io.Discard, reader); cancel() }()
	local, err := discoverLocalNetworks()
	if err != nil {
		return err
	}
	dir, err := os.MkdirTemp("", "GoConnect-proxy-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	data, err := json.Marshal(makeProxyFrontConfig(r, local))
	if err != nil {
		return err
	}
	runtime, err := runtimePath()
	if err != nil {
		return err
	}
	// Send credentials only through pipes. Ask the kernel to allocate the
	// port atomically. Never publish a port just because some process accepted.
	announcement := newProxyAnnouncement("Mixed(http+socks)[GoConnectLocal]")
	cmd := exec.Command(filepath.Join(runtime, "bin/mihomo"), "-d", dir, "-f", "-")
	cmd.Stdin = bytes.NewReader(data)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C"}
	cmd.Stdout = announcement
	cmd.Stderr = io.Discard
	if err = cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	defer func() {
		if e := stopChild(cmd, done); e != nil && result == nil {
			result = e
		}
	}()

	port, err := announcement.wait(ctx, done, r.Password)
	if ctx.Err() != nil {
		return nil
	}
	if err != nil {
		return err
	}
	emit(map[string]any{"event": "ready", "port": port})
	select {
	case <-ctx.Done():
		return nil
	case e := <-done:
		done <- e
		return errors.New("proxy exited")
	}
}

// Consume only the pinned core's initial listener announcement. Do not
// retain, write to disk or pass through the core's connection log.
type proxyAnnouncement struct {
	marker   string
	buf      []byte
	ready    chan uint16
	complete bool
}

func newProxyAnnouncement(name string) *proxyAnnouncement {
	return &proxyAnnouncement{marker: name + " proxy listening at: 127.0.0.1:", ready: make(chan uint16, 1)}
}

func (a *proxyAnnouncement) wait(ctx context.Context, done chan error, password string) (uint16, error) {
	select {
	case port := <-a.ready:
		return port, verifyProxyLogin(port, password)
	case <-ctx.Done():
		return 0, ctx.Err()
	case e := <-done:
		done <- e
		return 0, errors.New("proxy exited before ready")
	case <-time.After(15 * time.Second):
		return 0, errors.New("proxy readiness timeout")
	}
}

func (a *proxyAnnouncement) Write(data []byte) (int, error) {
	n := len(data)
	for !a.complete && len(data) > 0 {
		part, rest, end := bytes.Cut(data, []byte{'\n'})
		if len(a.buf) < 1024 {
			a.buf = append(a.buf, part[:min(len(part), 1024-len(a.buf))]...)
		}
		if !end {
			break
		}
		if _, tail, found := strings.Cut(string(a.buf), a.marker); found {
			port, err := strconv.ParseUint(strings.TrimSuffix(tail, "\""), 10, 16)
			if err == nil && port > 1023 {
				a.complete = true
				a.ready <- uint16(port)
			}
		}
		a.buf = nil
		data = rest
	}
	return n, nil
}

func verifyProxyLogin(port uint16, password string) error {
	conn, err := net.DialTimeout("tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(int(port))), time.Second)
	if err != nil {
		return err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(time.Second))
	exchange := func(request []byte, want [2]byte) bool {
		var reply [2]byte
		if _, err := conn.Write(request); err != nil {
			return false
		}
		_, err := io.ReadFull(conn, reply[:])
		return err == nil && reply == want
	}
	const user = "goconnect"
	auth := append([]byte{1, byte(len(user))}, user...)
	auth = append(auth, byte(len(password)))
	auth = append(auth, password...)
	// Offer both methods. A permissive server would select no authentication.
	if !exchange([]byte{5, 2, 0, 2}, [2]byte{5, 2}) || !exchange(auth, [2]byte{1, 0}) {
		return errors.New("proxy authentication unavailable")
	}
	return nil
}
