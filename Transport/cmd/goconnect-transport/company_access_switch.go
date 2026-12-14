package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"time"
)

// Only the helper builds config. A client can select a pre-reserved mode but
// cannot pass controller paths, proxies, routes or DNS endpoints in a command.
type companyCore struct {
	api         *http.Client
	port        uint16
	token, file string
	scope       *companyReservation
}

func (m companyCore) reload(ctx context.Context, config map[string]any) error {
	payload, err := json.Marshal(config)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(m.file), ".company-config-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(payload)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = os.Rename(f.Name(), m.file); err != nil {
		return err
	}
	// A non-forced apply retains the same listener, TUN and primary sockets.
	// Ask the core to read its own private file. Never send its contents.
	body, _ := json.Marshal(map[string]string{"path": m.file})
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, fmt.Sprintf("http://127.0.0.1:%d/configs", m.port), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+m.token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := m.api.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != http.StatusNoContent {
		return fmt.Errorf("company configuration reload HTTP %d", resp.StatusCode)
	}
	return nil
}

func (p *companyReservation) ownsDestination(value string) bool {
	if value == "" {
		return false
	}
	if a, err := netip.ParseAddr(value); err == nil {
		for _, network := range p.Networks {
			if q, err := netip.ParsePrefix(network); err == nil && q.Contains(a.Unmap()) {
				return true
			}
		}
		return false
	}
	for _, suffix := range p.Domains {
		if directDomainOverlap(suffix, domainRule{Domain: value}) {
			return true
		}
	}
	return false
}

// Close pre-change company streams only. In particular never request DELETE
// /connections, which would also tear down unrelated primary traffic.
func (m companyCore) retire(ctx context.Context) error {
	all, err := coreSnapshot(m.api, m.port, m.token)
	if err != nil {
		return err
	}
	for _, c := range all.Connections {
		d := c.Metadata
		if !m.scope.ownsDestination(d.Host) && !m.scope.ownsDestination(d.SniffHost) &&
			!m.scope.ownsDestination(d.DestinationIP) && !m.scope.ownsDestination(d.RemoteDestination) {
			continue
		}
		if !canonicalCompanyGeneration(c.ID) {
			return errors.New("invalid core connection ID")
		}
		if err = coreMutation(ctx, m.api, m.port, m.token, http.MethodDelete, "/connections/"+c.ID); err != nil {
			return err
		}
	}
	return nil
}

func (c *transparentConnection) accessSwitcher(parent context.Context, base routeRequest, g *companyGate, file string, checkLease func() error) func(companyCommand) (companyAccessPlan, error) {
	api := &http.Client{Timeout: 2 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	core := companyCore{api, c.port, base.Token, file, base.Company}
	return func(cmd companyCommand) (companyAccessPlan, error) {
		old := g.access
		if cmd.AccessMode == old.mode || checkLease() != nil {
			return old, errors.New("inactive access change")
		}
		current, err := c.ops.network(c.device)
		if err != nil || current != c.original {
			return old, errors.New("physical network changed")
		}
		p := *base.Company
		p.AccessMode = cmd.AccessMode
		p.LocalApprovals = cmd.LocalApprovals
		r := base
		r.Company = &p
		plan, err := c.companyPlanFor(r)
		if err == nil {
			err = c.verifyCompanyNetwork(plan)
		}
		if err != nil {
			return old, &companyAccessConflict{err}
		}
		if checkLease() != nil {
			return old, errSessionEnded
		}
		ctx, cancel := context.WithTimeout(parent, 5*time.Second)
		defer cancel()
		if plan.mode == companyVPN {
			// Serve a blocked response before switching the traffic rules.
			if err = g.installDNS(func() error {
				if ctx.Err() != nil {
					return ctx.Err()
				}
				return checkLease()
			}); err != nil {
				if e := g.releaseDNS(); e != nil {
					g.accessFatal = e
				}
				return old, err
			}
		}
		// Leave the old scoped resolver in place until the new rules are live.
		err = core.reload(ctx, c.companyConfig(plan, g))
		if err == nil {
			err = core.retire(ctx)
		}
		if err == nil && base.managedDNS != nil {
			err = c.ops.checkDNS(base.managedDNS.port)
		}
		if err == nil {
			err = checkLease()
		}
		if err == nil && plan.mode == companyVPN && !g.dnsIntact() {
			err = errors.New("company DNS lease lost")
		}
		if err != nil {
			// A timeout may have happened after application. Restore from the
			// trusted previous plan. Do not acknowledge an ambiguous policy.
			rollback, stop := context.WithTimeout(parent, 3*time.Second)
			defer stop()
			g.accessFatal = core.reload(rollback, c.companyConfig(old, g))
			if g.accessFatal == nil {
				g.accessFatal = core.retire(rollback)
			}
			if g.accessFatal == nil && base.managedDNS != nil {
				g.accessFatal = c.ops.checkDNS(base.managedDNS.port)
			}
			if plan.mode == companyVPN {
				g.accessFatal = errors.Join(g.accessFatal, g.releaseDNS())
			}
			return old, err
		}
		if old.mode == companyVPN {
			if err = g.releaseDNS(); err != nil {
				g.accessFatal = err
				return old, err
			}
		}
		return plan, nil
	}
}
