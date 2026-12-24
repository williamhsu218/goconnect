// Compiled in a temporary copy of the pinned Mihomo module, never packaged.
// Only this control runs a core in the same process as the socket owner.
package main

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub"
)

func TestLiveNativeAppChildProcess(t *testing.T) {
	if os.Geteuid() == 0 || os.Getenv("GOCONNECT_APP_CHILD_ROLE") != "child" {
		t.Fatal("expected unprivileged test child")
	}
	if os.Getenv("GOCONNECT_APP_CHILD_DELAY") == "1" {
		time.Sleep(1500 * time.Millisecond)
	}
	data, err := os.ReadFile(os.Getenv("GOCONNECT_TEST_CHILD_CONFIG"))
	if err != nil {
		t.Fatal(err)
	}
	var cfg struct {
		Tun        struct{ Enable *bool } `json:"tun"`
		DNS        struct{ Listen string }
		AllowLAN   bool   `json:"allow-lan"`
		Bind       string `json:"bind-address"`
		Controller string `json:"external-controller"`
		Proxies    []struct{ Type, Server string }
	}
	if err := json.Unmarshal(data, &cfg); err != nil {
		t.Fatal(err)
	}
	host, _, err := net.SplitHostPort(cfg.DNS.Listen)
	if err != nil || host != "127.0.0.1" || cfg.Tun.Enable == nil || *cfg.Tun.Enable ||
		cfg.AllowLAN || cfg.Bind != "127.0.0.1" || cfg.Controller != "" {
		t.Fatal("local fixture requires loopback listeners, no TUN or controller")
	}
	for _, p := range cfg.Proxies {
		if p.Type != "rematch" && (p.Type != "socks5" || p.Server != "127.0.0.1") {
			t.Fatal("non-loopback test proxy")
		}
	}
	C.SetHomeDir(t.TempDir())
	if err := hub.Parse(data); err != nil {
		t.Fatal(err)
	}
	// Populate this core's real mapping cache through its own DNS listener.
	resolver := net.Resolver{PreferGo: true, Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, cfg.DNS.Listen)
	}}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	name := os.Getenv("GOCONNECT_APP_CHILD_ADDRESS")
	ips, err := resolver.LookupNetIP(ctx, "ip4", name+".")
	if err != nil || len(ips) != 1 {
		t.Fatalf("expected one local DNS answer for %s: %v", name, err)
	}
	requestAppChild(t, ips[0].Unmap().String())
}
