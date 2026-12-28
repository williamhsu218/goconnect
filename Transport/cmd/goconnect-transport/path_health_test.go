package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

func TestPathHealthDegradesOnlyAfterConsecutiveProxyFailure(t *testing.T) {
	var tracker pathHealthTracker
	healthy := pathHealth{ProxyHTTPS: pathCheck{Result: "ok"}, ProxyDoH: pathCheck{Result: "ok"}, DirectHTTPS: pathCheck{Result: "connect"}}
	unhealthy := healthy
	unhealthy.ProxyDoH.Result = "dns_response"
	for _, check := range []struct {
		sample pathHealth
		state  string
	}{{healthy, "reachable"}, {unhealthy, "checking"}, {healthy, "reachable"}, {unhealthy, "checking"}, {unhealthy, "degraded"}, {healthy, "reachable"}} {
		if got := tracker.observe(check.sample).State; got != check.state {
			t.Fatalf("state %q, want %q", got, check.state)
		}
	}
}

func TestPathHealthIssueSeparatesProbePaths(t *testing.T) {
	for _, scenario := range []struct {
		https, doh, direct, issue string
	}{
		{"ok", "ok", "unavailable", ""},
		{"ok", "ok", "connect", ""},
		{"ok", "dns_response", "ok", "proxy_doh"},
		{"tls", "ok", "ok", "proxy_https"},
		{"tls", "connect", "ok", "proxy_path"},
		{"connect", "connect", "unavailable", "network"},
	} {
		sample := pathHealth{
			ProxyHTTPS: pathCheck{Result: scenario.https}, ProxyDoH: pathCheck{Result: scenario.doh},
			DirectHTTPS: pathCheck{Result: scenario.direct},
		}
		if got := pathHealthIssue(sample); got != scenario.issue {
			t.Errorf("results %q/%q/%q: issue %q, want %q", scenario.https, scenario.doh, scenario.direct, got, scenario.issue)
		}
	}
}

func TestPathHealthRechecksFirstAnomalyBeforeNextRegularSample(t *testing.T) {
	first := pathHealth{ProxyHTTPS: pathCheck{Result: "ok"}, ProxyDoH: pathCheck{Result: "tls"}, DirectHTTPS: pathCheck{Result: "ok"}}
	for _, confirmation := range []struct {
		title, https, doh, wantState, wantIssue string
	}{
		{"transient", "ok", "ok", "reachable", ""},
		{"confirmed", "ok", "tls", "degraded", "proxy_doh"},
		{"changed", "connect", "ok", "degraded", "unstable"},
	} {
		t.Run(confirmation.title, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), time.Second)
			defer cancel()
			probes := 0
			samples := pathHealthSamples(ctx, time.Hour, 0, time.Hour, func(context.Context) pathHealth {
				probes++
				if probes == 1 {
					return first
				}
				next := first
				next.ProxyHTTPS.Result = confirmation.https
				next.ProxyDoH.Result = confirmation.doh
				return next
			})
			if sample := <-samples; sample.State != "checking" || sample.Issue != "proxy_doh" {
				t.Fatalf("first sample: %+v", sample)
			}
			if sample := <-samples; sample.State != confirmation.wantState || sample.Issue != confirmation.wantIssue {
				t.Fatalf("confirmation: %+v", sample)
			}
			cancel()
			if _, open := <-samples; open {
				t.Fatal("unexpected extra confirmation probe")
			}
		})
	}
}

func TestPathHealthRechecksDegradedFasterForRecovery(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	probes := 0
	samples := pathHealthSamples(ctx, time.Hour, 0, 5*time.Millisecond, func(context.Context) pathHealth {
		probes++
		if probes <= 2 {
			return pathHealth{ProxyHTTPS: pathCheck{Result: "tls"}, ProxyDoH: pathCheck{Result: "connect"}, DirectHTTPS: pathCheck{Result: "ok"}}
		}
		return pathHealth{ProxyHTTPS: pathCheck{Result: "ok"}, ProxyDoH: pathCheck{Result: "ok"}, DirectHTTPS: pathCheck{Result: "ok"}}
	})
	if sample := <-samples; sample.State != "checking" || sample.Issue != "proxy_path" {
		t.Fatalf("first sample: %+v", sample)
	}
	if sample := <-samples; sample.State != "degraded" || sample.Issue != "proxy_path" {
		t.Fatalf("degraded sample: %+v", sample)
	}
	if sample := <-samples; sample.State != "reachable" || sample.Issue != "" {
		t.Fatalf("recovery sample: %+v", sample)
	}
	cancel()
}

func TestPathHealthActualHTTPSAndValidatedDoH(t *testing.T) {
	for _, mode := range []string{"valid", "wrong-question", "wrong-id", "invalid-message", "redirect"} {
		t.Run(mode, func(t *testing.T) {
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method == http.MethodHead && r.URL.Path == "/" {
					w.WriteHeader(http.StatusNoContent)
					return
				}
				if r.Method != http.MethodPost || r.URL.Path != "/dns-query" || r.Header.Get("Content-Type") != "application/dns-message" {
					t.Error("unexpected probe request")
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				if mode == "redirect" {
					http.Redirect(w, r, "https://localhost:1/dns-query", http.StatusTemporaryRedirect)
					return
				}
				var query dnsmessage.Message
				body, err := io.ReadAll(r.Body)
				if err != nil || query.Unpack(body) != nil || len(query.Questions) != 1 || query.Questions[0] != pathProbeQuestion {
					t.Error("invalid DoH query")
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				query.Response = true
				query.Answers = []dnsmessage.Resource{{
					Header: dnsmessage.ResourceHeader{Name: pathProbeQuestion.Name, Class: dnsmessage.ClassINET, TTL: 20},
					Body:   &dnsmessage.AResource{A: [4]byte{192, 0, 2, 42}},
				}}
				switch mode {
				case "wrong-question":
					query.Questions[0].Name = dnsmessage.MustNewName("other.example.")
				case "wrong-id":
					query.ID++
				}
				wire, err := query.Pack()
				if err != nil {
					t.Error(err)
				}
				if mode == "invalid-message" {
					wire = []byte("not a DNS reply")
				}
				w.Header().Set("Content-Type", "application/dns-message")
				_, _ = w.Write(wire)
			}))
			defer server.Close()
			client := server.Client()
			client.CheckRedirect = newPathProbeClient(nil).CheckRedirect
			client.Transport.(*http.Transport).DisableKeepAlives = true
			endpoint := pathProbeEndpoint{url: server.URL, provider: "cloudflare", family: 4}
			ok := checkProbeEndpoint(context.Background(), client, endpoint, false)
			if ok.Reason != "ok" || ok.ProbeTarget != "cloudflare" || ok.Family != 4 || ok.HTTPStatus != 204 ||
				ok.ConnectMS == nil || ok.TLSMS == nil || ok.ResponseMS == nil {
				t.Fatalf("HTTPS result or staged timing missing: %+v", ok)
			}
			want := "dns_response"
			if mode == "valid" {
				want = "ok"
			} else if mode == "redirect" {
				want = "http_status"
			}
			attempt := checkProbeEndpoint(context.Background(), client, endpoint, true)
			if attempt.Reason != want || attempt.ConnectMS == nil || attempt.TLSMS == nil || attempt.ResponseMS == nil {
				t.Fatalf("DoH got %+v, want %s with staged timings", attempt, want)
			}
		})
	}
}

func TestPathHealthExpectedEmptyHTTPSResponse(t *testing.T) {
	for _, tc := range []struct {
		name                   string
		status, additionalCode int
		dns, untrusted         bool
		want                   string
	}{
		{"original-https", http.StatusBadRequest, http.StatusBadRequest, false, false, "ok"},
		{"original-server-error", http.StatusServiceUnavailable, http.StatusBadRequest, false, false, "http_status"},
		{"ordinary-https", http.StatusBadRequest, 0, false, false, "http_status"},
		{"doh", http.StatusBadRequest, http.StatusBadRequest, true, false, "http_status"},
		{"untrusted-certificate", http.StatusBadRequest, http.StatusBadRequest, false, true, "tls"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if !tc.dns && (r.Method != http.MethodHead || r.ContentLength != 0 || r.URL.RawQuery != "") {
					t.Error("HTTPS reachability probe must send an empty HEAD request")
				}
				w.WriteHeader(tc.status)
			}))
			defer server.Close()
			client := server.Client()
			if tc.untrusted {
				var dialer net.Dialer
				client = newPathProbeClient(dialer.DialContext)
			}
			defer client.CloseIdleConnections()
			endpoint := pathProbeEndpoint{url: server.URL, provider: "alidns", family: 4, additionalHTTPSStatus: tc.additionalCode}
			if attempt := checkProbeEndpoint(context.Background(), client, endpoint, tc.dns); attempt.Reason != tc.want {
				t.Fatalf("probe got %+v, want %s", attempt, tc.want)
			}
		})
	}
}

func TestPathHealthRecordsEachAttemptAndOnlyReachedStages(t *testing.T) {
	peer := make(chan net.Conn, 1)
	dial := func(_ context.Context, _, address string) (net.Conn, error) {
		if address == "1.1.1.1:443" {
			return nil, errors.New("fixture dial failure")
		}
		front, back := net.Pipe()
		peer <- back
		return front, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	check := checkPath(ctx, dial, probeIPv4, false)
	select {
	case back := <-peer:
		_ = back.Close()
	default:
	}
	if len(check.Attempts) != 2 || check.Result != "tls" {
		t.Fatalf("missing ordered probe attempts: %+v", check)
	}
	first, second := check.Attempts[0], check.Attempts[1]
	if first.ProbeTarget != "cloudflare" || first.Reason != "connect" ||
		first.ConnectMS == nil || first.TLSMS != nil || first.ResponseMS != nil || first.TimedOut {
		t.Fatalf("unexpected connect timing: %+v", first)
	}
	if second.ProbeTarget != "google" || second.Reason != "tls" ||
		second.ConnectMS == nil || second.TLSMS == nil || second.ResponseMS != nil || !second.TimedOut {
		t.Fatalf("unexpected TLS timeout timing: %+v", second)
	}
}

func TestPathHealthQualityAndRecoveryAcrossDifferentIssues(t *testing.T) {
	var tracker pathHealthTracker
	ok := pathHealth{ProxyHTTPS: pathCheck{Result: "ok", DurationMS: 2000}, ProxyDoH: pathCheck{Result: "ok"}, DirectHTTPS: pathCheck{Result: "ok"}}
	if s := tracker.observe(ok); s.Quality != "slow" || s.State != "reachable" || s.SampleID != 1 {
		t.Fatal(s)
	}
	failed := ok
	failed.ProxyHTTPS.Result = "tls"
	if s := tracker.observe(failed); s.Issue != "proxy_https" || s.State != "checking" || s.ConsecutiveFailures != 1 {
		t.Fatal(s)
	}
	fallback := ok
	fallback.ProxyHTTPS.Attempts = []diagnosticDetails{{ProbeTarget: "cloudflare", Reason: "tls"}, {ProbeTarget: "google", Reason: "ok"}}
	if s := tracker.observe(fallback); s.State != "reachable" || s.Quality != "fallback" || s.Recovery != "transient" || s.ConsecutiveFailures != 0 {
		t.Fatal(s)
	}
	tracker.observe(failed)
	failed.ProxyDoH.Result = "response"
	if s := tracker.observe(failed); s.Issue != "unstable" || s.ConsecutiveFailures != 1 {
		t.Fatal(s)
	}
	for i := 2; i <= 3; i++ {
		if s := tracker.observe(failed); s.Issue != "proxy_path" || s.ConsecutiveFailures != i || s.State != "degraded" {
			t.Fatal(s)
		}
	}
	if s := tracker.observe(ok); s.Recovery != "recovered" || s.State != "reachable" || s.ConsecutiveFailures != 0 {
		t.Fatal(s)
	}
	if s := tracker.observe(ok); s.Recovery != "" {
		t.Fatal("stale recovery")
	}
}

func TestPathHealthProviderErrorsAreNotTunnelOutages(t *testing.T) {
	a := diagnosticDetails{ProbeTarget: "cloudflare", Reason: "tls"}
	b := diagnosticDetails{ProbeTarget: "google", Reason: "tls"}
	bad := pathCheck{Result: "tls", Attempts: []diagnosticDetails{a, b}}
	s := pathHealth{ProxyHTTPS: bad, ProxyDoH: bad, DirectHTTPS: pathCheck{Result: "ok"}}
	if issue := pathHealthIssue(s); issue != "proxy_path" {
		t.Fatal(issue)
	}
	s.ProxyDoH.Attempts = []diagnosticDetails{a, a}
	if issue := pathHealthIssue(s); issue != "probe_incomplete" {
		t.Fatal(issue)
	}
	a.HTTPStatus = http.StatusTooManyRequests
	s.ProxyDoH.Attempts = []diagnosticDetails{a, b}
	if issue := pathHealthIssue(s); issue != "probe_response" {
		t.Fatal(issue)
	}
	s.DirectHTTPS.Result = "tls"
	if issue := pathHealthIssue(s); issue != "network" {
		t.Fatal(issue)
	}
}

func TestPathHealthLongSleepAndClockRollbackResetConfirmation(t *testing.T) {
	for _, gap := range []int64{-500, 91_000} {
		var tracker pathHealthTracker
		s := pathHealth{ProxyHTTPS: pathCheck{Result: "tls"}, ProxyDoH: pathCheck{Result: "response"},
			DirectHTTPS: pathCheck{Result: "ok"}, StartedAt: 10_000, SampledAt: 11_000}
		tracker.observe(s)
		s.StartedAt, s.SampledAt = 14_000, 15_000
		tracker.observe(s)
		s.StartedAt, s.SampledAt = 15_000+gap, 16_000+gap
		got := tracker.observe(s)
		if got.State != "checking" || got.ConsecutiveFailures != 1 || got.SampleID != 3 {
			t.Fatalf("stale pre-suspend history: %+v", got)
		}
	}
}

func TestPathHealthTraceCapturesIOInsteadOfSerializationTime(t *testing.T) {
	dial := func(d time.Duration) contextDial {
		return func(_ context.Context, _, _ string) (net.Conn, error) {
			time.Sleep(d)
			return nil, errors.New("fixture")
		}
	}
	var tracker pathHealthTracker
	s := tracker.observe(runPathHealthSample(context.Background(), dial(110*time.Millisecond), dial(time.Millisecond), probeIPv4, probeIPv4[:1]))
	if s.DirectHTTPS.FinishedAt >= s.ProxyHTTPS.FinishedAt || s.DirectHTTPS.FinishedAt >= s.ProxyDoH.FinishedAt {
		t.Fatal("direct completion time lost")
	}
	count := 0
	s.trace("hysteria2", func(name string, index int64, d diagnosticDetails) {
		d = sanitizeDiagnosticDetails(d)
		count++
		if d.SampleID != 1 || d.StartedAt < s.StartedAt || d.FinishedAt < d.StartedAt || d.FinishedAt > s.SampledAt {
			t.Errorf("bad timing %s %+v", name, d)
		}
		if name == "path_health.state" && (d.NodeProtocol != "hysteria2" || d.Issue != "network" || d.State != "checking" || d.ConsecutiveFailures != 1) {
			t.Error("missing summary fields")
		}
	})
	if count != 9 {
		t.Fatalf("wanted one summary, three legs and five attempts, got %d", count)
	}
	d := sanitizeDiagnosticDetails(diagnosticDetails{State: "secret", Issue: "secret", Quality: "secret", Recovery: "secret", NodeProtocol: "secret"})
	if d.State != "unknown" || d.Issue != "unknown" || d.Quality != "unknown" || d.Recovery != "unknown" || d.NodeProtocol != "unknown" {
		t.Fatal("untrusted metadata entered trace")
	}
}
