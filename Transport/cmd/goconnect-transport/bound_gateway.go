package main

import (
	"net/netip"
	"slices"
	"strconv"
)

// A scoped subscription dialer does not require a machine-wide /32 bypass.
// This is intentionally not part of the imported subscription schema.
type boundGatewayState struct {
	Interface string `json:"interface"`
	Port      uint16 `json:"port"`
}

func publicNodeIPv4(gateway string) bool {
	a, err := netip.ParseAddr(gateway)
	if err != nil || !a.Is4() || !a.IsGlobalUnicast() || a.IsPrivate() || tailnetIPv4.Contains(a) {
		return false
	}
	ip := a.As4()
	return ip[0] != 0 && ip[0] < 224 && !(ip[0] == 198 && (ip[1] == 18 || ip[1] == 19))
}

func bindSubscriptionGateway(proxy map[string]any, gateway string, network func(string) (originalNetwork, error)) *boundGatewayState {
	if (proxy["type"] != "hysteria2" && proxy["type"] != "vless") || proxy["udp"] == false || !publicNodeIPv4(gateway) {
		return nil
	}
	var port uint16
	switch value := proxy["port"].(type) {
	case int:
		if value > 0 && value <= 65535 {
			port = uint16(value)
		}
	case string:
		if parsed, err := strconv.ParseUint(value, 10, 16); err == nil {
			port = uint16(parsed)
		}
	}
	if port == 0 {
		return nil
	}
	n, err := network("")
	hop, parseErr := netip.ParseAddr(n.Gateway)
	if err != nil || !physicalInterface.MatchString(n.Interface) || parseErr != nil || !hop.Is4() {
		return nil
	}
	proxy["interface-name"] = n.Interface
	return &boundGatewayState{Interface: n.Interface, Port: port}
}

func (r routeRequest) usesBoundGateway() bool {
	return r.BoundGateway != nil && len(r.RemoteNetworks) == 0 &&
		(r.Company == nil || !slices.Contains(r.Company.GatewayIPs, r.Gateway))
}

// Check BOTH path selections on startup and on every health check. A healthy
// default alone does not prove that interface-scoped traffic can leave, nor
// that ordinary UDP sent to a peer on the same exit reaches our capture.
func inspectSessionGateway(gateway string, original originalNetwork, device string, scoped bool, command func(string, ...string) ([]byte, error)) (bool, bool, error) {
	if !scoped {
		return inspectTransparentGateway(gateway, original, command)
	}
	outer, err := readPhysicalDefault("", command, "-n", "get", "-inet", "-ifscope", original.Interface, gateway)
	if err != nil {
		return false, false, err
	}
	if outer != original {
		return false, true, nil
	}
	peer, err := gatewayRouteInterfaceWith(gateway, command)
	return err == nil && peer == device, false, err
}
