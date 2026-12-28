package integration

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/net/proxy"
)

// Exercise the real subscription-session and pinned Mihomo client/server.
// All endpoints use literal loopback addresses. Only the original fixture
// flow is dropped. Neither process owns a TUN or contacts a network service.
func TestNodeRenewalReplacesStalledHY2OnSameSOCKS(t *testing.T) {
	runtime := os.Getenv("GOCONNECT_TEST_RUNTIME")
	if runtime == "" {
		t.Skip("requires isolated runtime")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	dir := t.TempDir()
	env := []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", "TMPDIR=" + dir, "HOME=" + dir}
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "loopback-fixture")
	}))
	defer origin.Close()
	// httptest provides a disposable fixture certificate.
	tlsFixture := httptest.NewTLSServer(http.NotFoundHandler())
	pair := tlsFixture.TLS.Certificates[0]
	tlsFixture.Close()
	key, err := x509.MarshalPKCS8PrivateKey(pair.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	for file, block := range map[string]*pem.Block{
		"cert.pem": {Type: "CERTIFICATE", Bytes: pair.Certificate[0]},
		"key.pem":  {Type: "PRIVATE KEY", Bytes: key},
	} {
		if err := os.WriteFile(filepath.Join(dir, file), pem.EncodeToMemory(block), 0600); err != nil {
			t.Fatal(err)
		}
	}
	listen := func() *net.UDPConn {
		conn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatal(err)
		}
		return conn
	}
	relay, reserved := listen(), listen()
	defer relay.Close()
	serverAddr := reserved.LocalAddr().(*net.UDPAddr).AddrPort()
	reserved.Close()
	serverConfig := map[string]any{
		"mode": "rule", "log-level": "silent", "allow-lan": false, "tun": map[string]any{"enable": false},
		"listeners": []any{map[string]any{
			"name": "fixture", "type": "hysteria2", "listen": "127.0.0.1", "port": serverAddr.Port(),
			"users":       map[string]string{"fixture": "loopback-only"},
			"certificate": filepath.Join(dir, "cert.pem"), "private-key": filepath.Join(dir, "key.pem"),
		}},
		"rules": []string{"IP-CIDR,127.0.0.1/32,DIRECT,no-resolve", "MATCH,REJECT"},
	}
	data, err := json.Marshal(serverConfig)
	if err != nil {
		t.Fatal(err)
	}
	conf := filepath.Join(dir, "server.json")
	if err := os.WriteFile(conf, data, 0600); err != nil {
		t.Fatal(err)
	}
	server := exec.CommandContext(ctx, filepath.Join(runtime, "bin/mihomo"), "-d", dir, "-f", conf)
	server.Env = env
	if err := server.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { cancel(); _ = server.Wait() }()

	var blocked, latest atomic.Uint32
	relayStopped := make(chan struct{})
	go func() {
		defer close(relayStopped)
		buf := make([]byte, 65536)
		var client netip.AddrPort
		for {
			n, from, err := relay.ReadFromUDPAddrPort(buf)
			if err != nil {
				return
			}
			if from == serverAddr {
				if client.IsValid() && uint32(client.Port()) != blocked.Load() {
					_, _ = relay.WriteToUDPAddrPort(buf[:n], client)
				}
				continue
			}
			if !from.Addr().IsLoopback() || uint32(from.Port()) == blocked.Load() {
				continue
			}
			client = from
			latest.Store(uint32(from.Port()))
			_, _ = relay.WriteToUDPAddrPort(buf[:n], serverAddr)
		}
	}()
	defer func() { relay.Close(); <-relayStopped }()

	cmd := exec.CommandContext(ctx, filepath.Join(runtime, "bin/GoConnectTransport"), "subscription-session")
	cmd.Env = env
	input, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		input.Close()
		if err := cmd.Wait(); err != nil {
			t.Errorf("fixture lease did not exit cleanly: %v", err)
		}
	}()
	token := strings.Repeat("fixture-", 6)
	node := map[string]any{"proxy": map[string]any{
		"type": "hysteria2", "name": "fixture", "server": "127.0.0.1", "port": relay.LocalAddr().(*net.UDPAddr).Port,
		"password": "loopback-only", "skip-cert-verify": true, "sni": "localhost",
	}}
	if err := json.NewEncoder(input).Encode(map[string]any{"node": node, "token": token}); err != nil {
		t.Fatal(err)
	}
	type message struct {
		Event  string
		Port   uint16
		Passed bool
	}
	dec := json.NewDecoder(out)
	await := func(want string) message {
		for {
			var m message
			if err := dec.Decode(&m); err != nil || m.Event == "error" {
				t.Fatalf("waiting for %s: %v", want, err)
			}
			if m.Event == want {
				return m
			}
			if m.Event == "ready" {
				t.Fatal("unexpected replacement of SOCKS endpoint")
			}
		}
	}
	port := await("ready").Port
	if port == 0 {
		t.Fatal("missing SOCKS endpoint")
	}
	get := func(secret string, timeout time.Duration) bool {
		dial, err := proxy.SOCKS5("tcp", fmt.Sprintf("127.0.0.1:%d", port), &proxy.Auth{User: "goconnect", Password: secret}, &net.Dialer{Timeout: timeout})
		if err != nil {
			t.Fatal(err)
		}
		client := &http.Client{Timeout: timeout, Transport: &http.Transport{DisableKeepAlives: true, DialContext: dial.(proxy.ContextDialer).DialContext}}
		resp, err := client.Get(origin.URL)
		if err != nil {
			return false
		}
		defer resp.Body.Close()
		b, err := io.ReadAll(resp.Body)
		return err == nil && string(b) == "loopback-fixture"
	}
	if !get(token, 6*time.Second) || latest.Load() == 0 {
		t.Fatal("initial HY2 request did not reach loopback origin")
	}
	blocked.Store(latest.Load())
	if get(token, 750*time.Millisecond) {
		t.Fatal("the original flow should be stalled")
	}
	for _, want := range []bool{true, false} {
		if _, err := io.WriteString(input, "renew-upstream\n"); err != nil {
			t.Fatal(err)
		}
		if await("upstream_reloaded").Passed != want {
			t.Fatalf("wrong renewal acknowledgement, expected %v", want)
		}
	}
	if !get(token, 6*time.Second) || blocked.Load() == latest.Load() {
		t.Fatal("new HY2 flow did not recover on original authenticated listener")
	}
	if get("incorrect", time.Second) {
		t.Fatal("renewal lost SOCKS authentication")
	}
}
