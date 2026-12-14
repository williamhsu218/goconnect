package main

import (
	"context"
	"encoding/base64"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"
)

type companyGateway struct {
	Host       string `json:"host"`
	Port       uint16 `json:"port"`
	ProxyToken string `json:"proxyToken"`
}

type companyGatewayLookup func(context.Context, string) ([]net.IP, error)

// Each credential is confined to one host and port. Authentication redirects
// and CSTP reconnects cannot hop to another saved gateway.
type companyOuterTarget struct {
	host, authorization string
	port                uint16
	networks            []string
	lookup              companyGatewayLookup
	mu                  sync.Mutex
	ips                 []string
}

func (r companyReservation) outerTargets(token string, lookup companyGatewayLookup) ([]*companyOuterTarget, error) {
	gateways := append([]companyGateway{{r.GatewayHost, r.GatewayPort, token}}, r.AlternateGateways...)
	var targets []*companyOuterTarget
	for i, g := range gateways {
		if g.Host == "" || strings.ContainsAny(g.Host, " /\\\r\n\x00:@") || g.Port == 0 || !validCompanyProxyToken(g.ProxyToken) || (i > 0 && g.ProxyToken == token) {
			return nil, errors.New("invalid company gateway")
		}
		target := &companyOuterTarget{
			host: strings.ToLower(g.Host), port: g.Port, networks: r.Networks, lookup: lookup,
			authorization: "Basic " + base64.StdEncoding.EncodeToString([]byte("goconnect:"+g.ProxyToken)),
		}
		if i == 0 && (len(r.GatewayIPs) > 0 || r.AccessMode == "") {
			if err := target.pin(r.GatewayIPs); err != nil {
				return nil, err
			}
		}
		targets = append(targets, target)
	}
	return targets, nil
}

func (t *companyOuterTarget) pin(ips []string) error {
	if len(ips) < 1 || len(ips) > 4 {
		return errors.New("invalid company gateway address count")
	}
	for i, raw := range ips {
		ip, err := netip.ParseAddr(raw)
		if err != nil || !ip.Is4() || !ip.IsGlobalUnicast() || ip.IsLinkLocalUnicast() || slices.Contains(ips[:i], raw) ||
			netip.MustParsePrefix(managedDNSFakeIPRange).Contains(ip) ||
			netip.MustParsePrefix(systemCaptureAddress+"/30").Contains(ip) ||
			validateCompanyGateway(t.networks, ip) != nil {
			return errors.New("unusable company gateway address")
		}
	}
	t.ips = slices.Clone(ips)
	return nil
}

// Resolve once, on the first authenticated CONNECT for the exact authority.
// Hold only this target's lock. DNS never blocks route polling or revocation.
func (t *companyOuterTarget) addresses(ctx context.Context, host string) ([]string, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if host != t.host {
		if slices.Contains(t.ips, host) {
			return []string{host}, nil
		}
		return nil, nil
	}
	if len(t.ips) == 0 {
		ips := []string{host}
		if ip, err := netip.ParseAddr(host); err != nil || !ip.Is4() {
			if t.lookup == nil || !validDirectDomain(host) {
				return nil, errors.New("company gateway DNS unavailable")
			}
			ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
			defer cancel()
			resolved, err := t.lookup(ctx, host)
			if err != nil {
				return nil, err
			}
			ips = nil
			for _, address := range resolved {
				if !slices.Contains(ips, address.String()) {
					ips = append(ips, address.String())
				}
			}
		}
		if err := t.pin(ips); err != nil {
			return nil, err
		}
	}
	return t.ips, nil
}
