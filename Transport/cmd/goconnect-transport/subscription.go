package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"gopkg.in/yaml.v3"
)

// Subscription data never enters the privileged service. Only a selected, reduced
// proxy definition is consumed by a normal-user core with no TUN. Its statistics
// controller binds only to loopback and requires the session's random secret.
type subscriptionNode struct {
	Name  string         `json:"name"`
	Type  string         `json:"type"`
	Proxy map[string]any `json:"proxy"`
}
type subscriptionData struct {
	Name             string             `json:"name"`
	URL              string             `json:"url"`
	Nodes            []subscriptionNode `json:"nodes"`
	Updated          int64              `json:"updated"`
	UserInfo         string             `json:"userInfo"`
	UnsupportedCount int                `json:"unsupportedCount"`
}
type subscriptionOperation struct {
	URL string `json:"url"`
}

const subscriptionLimit = 8 << 20

var errNoSupportedNodes = errors.New("no supported nodes")

func parseSubscription(data []byte) ([]subscriptionNode, error) {
	if len(data) > subscriptionLimit {
		return nil, errors.New("subscription too large")
	}
	var doc struct {
		Proxies []struct {
			Fields  map[string]any `yaml:",inline"`
			Reality yaml.Node      `yaml:"reality-opts"`
		} `yaml:"proxies"`
	}
	if yaml.Unmarshal(data, &doc) != nil || len(doc.Proxies) == 0 || len(doc.Proxies) > 5000 {
		return nil, errors.New("invalid Clash subscription")
	}
	nodes := []subscriptionNode{}
	names := map[string]bool{}
	for _, entry := range doc.Proxies {
		raw := entry.Fields
		name, _ := raw["name"].(string)
		kind, _ := raw["type"].(string)
		if name == "" || names[name] {
			return nil, errors.New("duplicate or missing node name")
		}
		names[name] = true
		switch kind {
		case "anytls", "hysteria2", "vmess", "vless", "trojan", "ss", "socks5", "http":
		default:
			continue
		}
		// This core runs a single selected node. Dropping a named upstream
		// would silently bypass a required hop and change the connection.
		if dialer, present := raw["dialer-proxy"]; present && dialer != "" && dialer != "DIRECT" {
			continue
		}
		if plugin, present := raw["plugin"]; present && plugin != "" {
			continue
		}
		if network, present := raw["network"]; present && network != "" && network != "tcp" && network != "ws" && network != "grpc" {
			continue
		}
		safe := map[string]any{}
		for _, key := range strings.Fields("name type server port username password uuid alterId cipher network udp tls servername sni skip-cert-verify client-fingerprint fingerprint alpn up down obfs obfs-password flow packet-encoding") {
			if v, ok := raw[key]; ok {
				safe[key] = v
			}
		}
		if !entry.Reality.IsZero() {
			if kind != "vless" && kind != "trojan" {
				continue
			}
			// The bundled core wires REALITY into TCP and gRPC, and VLESS opts into TLS explicitly.
			if network, present := raw["network"]; present && network != "" && network != "tcp" && network != "grpc" {
				continue
			}
			if kind == "vless" && raw["tls"] != true {
				continue
			}
			opts, ok := subscriptionRealityOptions(&entry.Reality)
			if !ok {
				continue
			}
			safe["reality-opts"] = opts
			if value, present := raw["tcp-receive-buffer"]; present && kind == "vless" && raw["network"] != "grpc" {
				buffer, ok := subscriptionTCPReceiveBuffer(value)
				if !ok {
					continue
				}
				if buffer != 0 {
					safe["tcp-receive-buffer"] = buffer
				}
			}
			if value, present := raw["encryption"]; kind == "vless" && present {
				encryption, ok := value.(string)
				if !ok {
					continue
				}
				safe["encryption"] = encryption
			}
		}
		if ws, ok := raw["ws-opts"].(map[string]any); ok {
			out := map[string]any{}
			for _, key := range []string{"path", "headers", "max-early-data", "early-data-header-name"} {
				if v, ok := ws[key]; ok {
					out[key] = v
				}
			}
			safe["ws-opts"] = out
		}
		if _, ok := safe["ws-opts"]; !ok {
			if path, ok := raw["ws-path"].(string); ok {
				safe["ws-opts"] = map[string]any{"path": path, "headers": raw["ws-headers"]}
			}
		}
		if g, ok := raw["grpc-opts"].(map[string]any); ok {
			safe["grpc-opts"] = map[string]any{"grpc-service-name": g["grpc-service-name"]}
		}
		server, ok := safe["server"].(string)
		if !ok || server == "" || strings.ContainsAny(server, "/\x00\r\n") {
			return nil, errors.New("invalid node server")
		}
		nodes = append(nodes, subscriptionNode{name, kind, safe})
	}
	if len(nodes) == 0 {
		return nil, errNoSupportedNodes
	}
	return nodes, nil
}

func subscriptionTCPReceiveBuffer(value any) (int, bool) {
	const maximum = 8 << 20
	switch size := value.(type) {
	case int:
		return size, size >= 0 && size <= maximum
	case float64:
		// Saved JSON nodes are revalidated through YAML before a session starts.
		if size >= 0 && size <= maximum && float64(int(size)) == size {
			return int(size), true
		}
	}
	return 0, false
}

// Decode identifiers from their YAML spelling so a numeric short ID keeps its leading zeros.
func subscriptionRealityOptions(node *yaml.Node) (map[string]any, bool) {
	var opts struct {
		PublicKey             string  `yaml:"public-key"`
		ShortID               *string `yaml:"short-id"`
		SupportX25519MLKEM768 *bool   `yaml:"support-x25519mlkem768"`
	}
	if err := node.Decode(&opts); err != nil || len(opts.PublicKey) != base64.RawURLEncoding.EncodedLen(32) {
		return nil, false
	}
	if key, err := base64.RawURLEncoding.DecodeString(opts.PublicKey); err != nil || len(key) != 32 {
		return nil, false
	}
	safe := map[string]any{"public-key": opts.PublicKey}
	if opts.ShortID != nil {
		id := *opts.ShortID
		if len(id) > 16 {
			return nil, false
		}
		if _, err := hex.DecodeString(id); err != nil {
			return nil, false
		}
		safe["short-id"] = id
	}
	if opts.SupportX25519MLKEM768 != nil {
		safe["support-x25519mlkem768"] = *opts.SupportX25519MLKEM768
	}
	return safe, true
}

func subscriptionUnsupported(data []byte, nodes []subscriptionNode) int {
	var doc struct {
		Proxies []map[string]any `yaml:"proxies"`
	}
	yaml.Unmarshal(data, &doc)
	return len(doc.Proxies) - len(nodes)
}
func subscriptionCommand(ctx context.Context, importing bool) error {
	var results []subscriptionData
	if importing {
		account, err := user.Current()
		if err != nil {
			return err
		}
		home := account.HomeDir
		base := filepath.Join(home, "Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")
		data, err := os.ReadFile(filepath.Join(base, "profiles.yaml"))
		if err != nil {
			fail("未找到 Clash Verge 订阅。请先在本机配置订阅。")
			return err
		}
		var profiles struct {
			Items []struct {
				Type string `yaml:"type"`
				Name string `yaml:"name"`
				File string `yaml:"file"`
				URL  string `yaml:"url"`
			} `yaml:"items"`
		}
		if err = yaml.Unmarshal(data, &profiles); err != nil {
			return err
		}
		for _, p := range profiles.Items {
			if p.Type != "remote" {
				continue
			}
			if filepath.Base(p.File) != p.File {
				return errors.New("invalid profile file")
			}
			data, err = os.ReadFile(filepath.Join(base, "profiles", p.File))
			if err != nil {
				return err
			}
			nodes, e := parseSubscription(data)
			if e != nil {
				fail("订阅格式不受支持，原文件未修改。")
				return e
			}
			results = append(results, subscriptionData{Name: p.Name, URL: p.URL, Nodes: nodes, Updated: time.Now().Unix(), UnsupportedCount: subscriptionUnsupported(data, nodes)})
		}
	} else {
		var request subscriptionOperation
		if json.NewDecoder(io.LimitReader(os.Stdin, 65536)).Decode(&request) != nil {
			return errors.New("invalid request")
		}
		payload, err := fetchSubscriptionData(ctx, request.URL)
		if err != nil {
			return err
		}
		results = []subscriptionData{payload}
	}
	if results == nil {
		results = []subscriptionData{}
	}
	emit(results)
	return nil
}

// A subscription refresh is a read-only GET. Retry only transport interruptions
// before a response arrives, preserving the same route, TLS checks and deadline.
func requestSubscription(client *http.Client, req *http.Request) (*http.Response, error) {
	for attempt := 0; ; attempt++ {
		resp, err := client.Do(req.Clone(req.Context()))
		if err == nil || resp != nil || attempt >= 2 || req.Context().Err() != nil {
			return resp, err
		}
		var networkError net.Error
		if !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) &&
			!errors.Is(err, syscall.ECONNRESET) && !errors.Is(err, syscall.EPIPE) &&
			!(errors.As(err, &networkError) && networkError.Timeout()) {
			return nil, err
		}
		select {
		case <-req.Context().Done():
			return nil, req.Context().Err()
		case <-time.After(time.Duration(attempt+1) * 200 * time.Millisecond):
		}
	}
}

func fetchSubscriptionData(ctx context.Context, rawURL string) (subscriptionData, error) {
	u, err := url.Parse(rawURL)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil {
		fail("请输入 HTTPS 订阅地址。")
		return subscriptionData{}, errors.New("invalid URL")
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	client := http.Client{CheckRedirect: func(r *http.Request, via []*http.Request) error {
		if len(via) >= 5 || r.URL.Scheme != "https" {
			return errors.New("unsafe redirect")
		}
		return nil
	}}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return subscriptionData{}, errors.New("invalid URL")
	}
	// Some providers select their modern AnyTLS/Hysteria2 template only for
	// the Clash Verge client family. Preserve that subscription compatibility.
	req.Header.Set("User-Agent", "clash-verge/v2.5.2")
	resp, err := requestSubscription(&client, req)
	if err != nil {
		fail("订阅更新失败，请检查网络或订阅有效期。已保留上次内容。")
		return subscriptionData{}, errors.New("fetch failed")
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		fail("订阅服务器未返回可用内容。已保留上次内容。")
		return subscriptionData{}, errors.New("HTTP status")
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, subscriptionLimit+1))
	if err != nil {
		return subscriptionData{}, err
	}
	nodes, err := parseSubscription(data)
	if err != nil {
		if errors.Is(err, errNoSupportedNodes) {
			fail("订阅中没有可独立使用的受支持节点。已保留上次内容。")
		} else {
			fail("需要包含 proxies 的 Clash YAML 订阅。已保留上次内容。")
		}
		return subscriptionData{}, err
	}
	return subscriptionData{Name: "新订阅", URL: rawURL, Nodes: nodes, Updated: time.Now().Unix(), UserInfo: resp.Header.Get("subscription-userinfo"), UnsupportedCount: subscriptionUnsupported(data, nodes)}, nil
}

func subscriptionSession(parent context.Context) (err error) {
	defer func() {
		if err != nil {
			fail("订阅节点未能建立连接，请更新订阅或选择其它节点。")
		}
	}()
	// Bound the initial frame, not the lifetime of the stdin lease. ReadSlice
	// fails closed on oversized frames without accumulating more memory.
	reader := bufio.NewReaderSize(os.Stdin, 65537)
	line, e := reader.ReadSlice('\n')
	if e != nil || len(line) > 65536 {
		return errors.New("invalid request")
	}
	var r struct {
		Node           subscriptionNode `json:"node"`
		Token          string           `json:"token"`
		TestInterface  string           `json:"testInterface,omitempty"`
		LocalProxyOnly bool             `json:"localProxyOnly,omitempty"`
	}
	if json.Unmarshal(line, &r) != nil || len(r.Token) < 32 || (r.LocalProxyOnly && !validCompanyProxyToken(r.Token)) {
		return errors.New("invalid node")
	}
	// Re-apply the whitelist even when reading our own cache.
	data, _ := yaml.Marshal(map[string]any{"proxies": []map[string]any{r.Node.Proxy}})
	nodes, e := parseSubscription(data)
	if e != nil {
		return e
	}
	if len(nodes) != 1 {
		return errors.New("unsupported node")
	}
	proxy := nodes[0].Proxy
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	renew := make(chan struct{}, 1)
	go readNodeLease(reader, renew, cancel)
	host := proxy["server"].(string)
	lookupCtx, lookupCancel := context.WithTimeout(ctx, 10*time.Second)
	defer lookupCancel()
	var ips []net.IP
	if r.TestInterface != "" {
		ips, e = physicalNodeAddresses(lookupCtx, host, r.TestInterface)
		if e != nil {
			emit(map[string]string{"event": "error", "code": "probe_path_unavailable"})
			return e
		}
		proxy["interface-name"] = r.TestInterface
	} else {
		ips, e = net.DefaultResolver.LookupIP(lookupCtx, "ip", host)
	}
	if e != nil || len(ips) == 0 {
		return errors.New("resolve node")
	}
	// Reuse a single physical-default snapshot for family selection and
	// interface binding. A single-address node need not look it up twice.
	primary := sync.OnceValues(func() (originalNetwork, error) { return primaryPhysicalNetwork("") })
	gateway, e := subscriptionGateway(ips, primary)
	if e != nil {
		return e
	}
	var bound *boundGatewayState
	if r.TestInterface == "" {
		bound = bindSubscriptionGateway(proxy, gateway, primary)
	}
	proxy["server"] = gateway
	proxy["name"] = "Selected"
	if ws, ok := proxy["ws-opts"].(map[string]any); ok {
		headers, ok := ws["headers"].(map[string]any)
		if !ok {
			headers = map[string]any{}
		}
		if headers["Host"] == nil && headers["host"] == nil {
			headers["Host"] = host
		}
		ws["headers"] = headers
	}
	if net.ParseIP(host) == nil {
		if proxy["sni"] == nil {
			proxy["sni"] = host
		}
		if proxy["servername"] == nil {
			proxy["servername"] = host
		}
	}
	var port uint16
	if !r.LocalProxyOnly {
		port, e = freePort()
		if e != nil {
			return e
		}
	}
	controllerPort, e := freePort()
	if e != nil || controllerPort == port {
		return errors.New("statistics port unavailable")
	}
	cfg := map[string]any{"mode": "rule", "log-level": "silent", "ipv6": true, "allow-lan": false, "bind-address": "127.0.0.1", "dns": map[string]any{"enable": false}, "tun": map[string]any{"enable": false}, "profile": map[string]any{"store-selected": false}, "proxies": []map[string]any{proxy}, "rules": []string{"MATCH,Selected"}}
	var announcement *proxyAnnouncement
	if r.LocalProxyOnly {
		cfg["listeners"] = tcpProxyListener("GoConnectUpstream", "socks", r.Token)
		cfg["log-level"] = "info"
		cfg["find-process-mode"] = "off"
		announcement = newProxyAnnouncement("SOCKS[GoConnectUpstream]")
	} else {
		cfg["socks-port"] = port
		cfg["authentication"] = []string{"goconnect:" + r.Token}
	}
	configureSubscriptionDNS(cfg, proxy)
	cfg["external-controller"] = net.JoinHostPort("127.0.0.1", strconv.Itoa(int(controllerPort)))
	cfg["secret"] = r.Token
	dir, e := os.MkdirTemp("", "GoConnect-node-")
	if e != nil {
		return e
	}
	defer os.RemoveAll(dir)
	data, e = json.Marshal(cfg)
	if e != nil {
		return e
	}
	path := filepath.Join(dir, "config.json")
	if r.LocalProxyOnly {
		path = "-"
	} else if e = os.WriteFile(path, data, 0600); e != nil {
		return e
	}
	self, _ := os.Executable()
	cmd := exec.CommandContext(ctx, filepath.Join(filepath.Dir(self), "mihomo"), "-d", dir, "-f", path)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C"}
	cmd.Stdout = io.Discard
	if r.LocalProxyOnly {
		cmd.Stdin = bytes.NewReader(data)
		cmd.Stdout = announcement
	}
	cmd.Stderr = io.Discard
	if e = cmd.Start(); e != nil {
		return e
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	defer func() {
		if e := stopChild(cmd, done); e != nil {
			err = e
		}
	}()
	if r.LocalProxyOnly {
		port, e = announcement.wait(ctx, done, r.Token)
		if ctx.Err() != nil {
			return nil
		}
		if e != nil {
			return e
		}
	} else {
		ready := false
		for i := 0; i < 100; i++ {
			select {
			case e := <-done:
				done <- e
				if e == nil {
					e = errors.New("core ended")
				}
				return e
			case <-ctx.Done():
				return nil
			default:
			}
			c, e := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(int(port))), 100*time.Millisecond)
			if e == nil {
				c.Close()
				ready = true
				break
			}
			time.Sleep(50 * time.Millisecond)
		}
		if !ready {
			cancel()
			return errors.New("core not ready")
		}
	}
	emit(map[string]any{"event": "ready", "port": port, "gateway": gateway, "addresses": []string{}, "boundGateway": bound})
	stopMetrics := monitorNodeTotals(ctx, controllerPort, r.Token, emit)
	defer stopMetrics()
	var limiter renewalLimiter
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-renew:
			ok := !r.LocalProxyOnly && r.TestInterface == "" && limiter.allow(time.Now()) &&
				reloadNodeAdapter(ctx, controllerPort, r.Token)
			if ctx.Err() == nil {
				emit(map[string]any{"event": "upstream_reloaded", "passed": ok})
			}
		case e := <-done:
			done <- e
			if e == nil {
				return errors.New("core ended")
			}
			return e
		}
	}
}

// Keep the resolver's order within each family. The physical route lookup
// tries IPv4 first, so an IPv6 default means the IPv4 path was unavailable.
func subscriptionGateway(ips []net.IP, primary func() (originalNetwork, error)) (string, error) {
	var v4, v6 net.IP
	for _, ip := range ips {
		// Retain explicit local proxy endpoints, including loopback fixtures.
		if !ip.IsGlobalUnicast() && !ip.IsLoopback() {
			continue
		}
		if a := ip.To4(); a != nil {
			if v4 == nil && a[0] != 0 && a[0] < 224 {
				v4 = a
			}
		} else if v6 == nil {
			v6 = ip
		}
	}
	if v4 != nil && v6 != nil {
		if path, err := primary(); err == nil && gatewayTableFamily(path.Gateway) == "inet6" {
			return v6.String(), nil
		}
	}
	if v4 != nil {
		return v4.String(), nil
	}
	if v6 != nil {
		return v6.String(), nil
	}
	return "", errors.New("resolve node: no usable address")
}
