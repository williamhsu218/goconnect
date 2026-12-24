package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/netip"
	"strings"
)

// The privileged service accepts a fixed file name and only data. It never
// sees a user's source URL, YAML, refresh policy, local path or proxy names.
const maxRuleSetBytes = 8 << 20
const maxRuleSetEntries = 240000
const directDomainsProvider = "GoConnectDirectDomains"
const directAddressesProvider = "GoConnectDirectAddresses"

type ruleSetManifest struct {
	Bytes   int    `json:"bytes"`
	Entries int    `json:"entries"`
	SHA256  string `json:"sha256"`
}

type directRuleSet struct {
	domains  []string
	networks []netip.Prefix
}

var errInvalidRuleSet = errors.New("共享规则内容无效或已变化，请重新预览后再连接。")

func (m *ruleSetManifest) valid() bool {
	if m == nil || m.Bytes <= 0 || m.Bytes > maxRuleSetBytes || m.Entries <= 0 || m.Entries > maxRuleSetEntries || len(m.SHA256) != 64 {
		return false
	}
	_, err := hex.DecodeString(m.SHA256)
	return err == nil
}

func (m *ruleSetManifest) parse(data []byte) (*directRuleSet, error) {
	if !m.valid() || len(data) != m.Bytes || data[len(data)-1] != '\n' {
		return nil, errInvalidRuleSet
	}
	digest := sha256.Sum256(data)
	if hex.EncodeToString(digest[:]) != m.SHA256 {
		return nil, errInvalidRuleSet
	}
	rules := &directRuleSet{}
	seen := make(map[string]struct{}, m.Entries)
	n := 0
	for line := range strings.SplitSeq(string(data[:len(data)-1]), "\n") {
		n++
		if n > m.Entries || len(line) == 0 || len(line) > 255 {
			return nil, errInvalidRuleSet
		}
		if _, ok := seen[line]; ok {
			continue
		}
		seen[line] = struct{}{}
		if name, ok := strings.CutPrefix(line, "+."); ok {
			// GeoSite includes deliberate top-level suffixes such as +.cn.
			if !validDirectDomain(name) && !validRuleSetTLD(name) {
				return nil, errInvalidRuleSet
			}
			rules.domains = append(rules.domains, line)
		} else if name, ok := strings.CutPrefix(line, "="); ok {
			if !validDirectDomain(name) {
				return nil, errInvalidRuleSet
			}
			rules.domains = append(rules.domains, name)
		} else {
			p, valid := directIPPrefix(line)
			if !valid || p.String() != line {
				return nil, errInvalidRuleSet
			}
			rules.networks = append(rules.networks, p)
		}
	}
	if n != m.Entries {
		return nil, errInvalidRuleSet
	}
	return rules, nil
}

func validRuleSetTLD(label string) bool {
	if len(label) < 2 || len(label) > 63 || strings.Contains(label, ".") || !validDirectDomain("x."+label) {
		return false
	}
	if strings.HasPrefix(label, "xn--") {
		return len(label) > 4
	}
	for _, c := range label {
		if c < 'a' || c > 'z' {
			return false
		}
	}
	return true
}

// Use the native domain trie and address set. Expanding hundreds of thousands
// of individual rules into every rematch chain would make lookup linear.
func (s *directRuleSet) appendRules(cfg map[string]any, rules []string, target string) []string {
	if s == nil {
		return rules
	}
	providers := map[string]any{}
	if len(s.domains) > 0 {
		providers[directDomainsProvider] = map[string]any{"type": "inline", "behavior": "domain", "payload": s.domains}
		rules = append(rules, "RULE-SET,"+directDomainsProvider+","+target)
	}
	if len(s.networks) > 0 {
		entries := make([]string, len(s.networks))
		for i, p := range s.networks {
			entries[i] = p.String()
		}
		providers[directAddressesProvider] = map[string]any{"type": "inline", "behavior": "ipcidr", "payload": entries}
		rules = append(rules, "RULE-SET,"+directAddressesProvider+","+target+",no-resolve")
	}
	cfg["rule-providers"] = providers
	return rules
}
