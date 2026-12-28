package main

import (
	"errors"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// Only fixed labels and numeric metadata, never errors, argv or core output.
type diagnosticDetails struct {
	Stage               string              `json:"stage,omitempty"`
	Reason              string              `json:"reason,omitempty"`
	Check               string              `json:"check,omitempty"`
	Command             string              `json:"command,omitempty"`
	OperationID         uint64              `json:"operationID,omitempty"`
	SampleID            uint64              `json:"sampleID,omitempty"`
	StartedAt           int64               `json:"startedAt,omitempty"`
	FinishedAt          int64               `json:"finishedAt,omitempty"`
	State               string              `json:"state,omitempty"`
	Issue               string              `json:"issue,omitempty"`
	Quality             string              `json:"quality,omitempty"`
	Recovery            string              `json:"recovery,omitempty"`
	ConsecutiveFailures int                 `json:"consecutiveFailures,omitempty"`
	NodeProtocol        string              `json:"nodeProtocol,omitempty"`
	DurationMS          int64               `json:"durationMs,omitempty"`
	ProbeTarget         string              `json:"probeTarget,omitempty"`
	ConnectMS           *int64              `json:"connectMs,omitempty"`
	TLSMS               *int64              `json:"tlsMs,omitempty"`
	FirstByteMS         *int64              `json:"firstByteMs,omitempty"`
	ResponseMS          *int64              `json:"responseMs,omitempty"`
	TimedOut            bool                `json:"timedOut,omitempty"`
	TimeoutMS           int64               `json:"timeoutMs,omitempty"`
	ExitCode            *int                `json:"exitCode,omitempty"`
	Signal              int                 `json:"signal,omitempty"`
	Errno               int                 `json:"errno,omitempty"`
	RouteIndex          *int                `json:"routeIndex,omitempty"`
	Family              int                 `json:"family,omitempty"`
	PrefixBits          *int                `json:"prefixBits,omitempty"`
	Scoped              *bool               `json:"scoped,omitempty"`
	Interface           string              `json:"interface,omitempty"`
	ExpectedInterface   string              `json:"expectedInterface,omitempty"`
	ActualInterface     string              `json:"actualInterface,omitempty"`
	GatewayChanged      bool                `json:"gatewayChanged,omitempty"`
	HTTPStatus          int                 `json:"httpStatus,omitempty"`
	CleanupFailures     int                 `json:"cleanupFailures,omitempty"`
	StopFailed          bool                `json:"stopFailed,omitempty"`
	Cleanup             []diagnosticDetails `json:"cleanup,omitempty"`
}

var diagnosticInterface = regexp.MustCompile(`^(en|bridge|bond|vnic|vmnet|utun|tun|lo)[0-9]{1,5}$`)

func allowedDiagnosticLabel(value, allowed string) string {
	if value == "" {
		return ""
	}
	for _, label := range strings.Fields(allowed) {
		if value == label {
			return value
		}
	}
	return "unknown"
}

func sanitizeDiagnosticDetails(d diagnosticDetails) diagnosticDetails {
	d.Stage = allowedDiagnosticLabel(d.Stage, "unknown control lock recovery apps network local tailscale company address device port runtime journal config core_start core_ready dns_snapshot dns_install routing health_dns health_network health_gateway health_core path_health lease cleanup core_stop remove worker service command")
	reasons := "unknown operation_failed panic context_canceled lease_missing lease_unreadable lease_token_mismatch lease_expired lease_future owner_missing owner_changed core_exited core_start_timeout network_changed network_unavailable network_query_failed gateway_changed gateway_query_failed core_unresponsive dns_install_failed dns_unavailable dns_restore_failed dns_lease_repaired dns_repair_throttled read_failed delete_failed recheck_failed delete_still_present invalid_route route_missing route_add_incomplete journal_write_failed directory_remove_failed core_stop_failed system_timeout command_failed command_slow command_late success tun_missing tun_down tun_address_mismatch controller_timeout controller_connect_failed controller_http_failed controller_decode_failed tun_disabled ok connect tls response http_status dns_response unavailable request reachable checking degraded proxy_doh proxy_https proxy_path network unstable"
	reasons += " company_dns_lost dns_lease_lost dns_listener_failed dns_listener_timeout"
	reasons += " probe_response probe_incomplete"
	d.State = allowedDiagnosticLabel(d.State, "reachable checking degraded")
	d.Issue = allowedDiagnosticLabel(d.Issue, "proxy_doh proxy_https proxy_path network unstable probe_response probe_incomplete")
	d.Quality = allowedDiagnosticLabel(d.Quality, "slow fallback")
	d.Recovery = allowedDiagnosticLabel(d.Recovery, "transient recovered")
	d.NodeProtocol = allowedDiagnosticLabel(d.NodeProtocol, "anyconnect anytls hysteria2 vmess vless trojan ss socks5 http")
	d.Reason = allowedDiagnosticLabel(d.Reason, reasons)
	d.Check = allowedDiagnosticLabel(d.Check, reasons)
	d.ProbeTarget = allowedDiagnosticLabel(d.ProbeTarget, "cloudflare google alidns")
	for _, field := range []**int64{&d.ConnectMS, &d.TLSMS, &d.ResponseMS, &d.FirstByteMS} {
		if *field != nil {
			n := **field
			*field = &n
		}
	}
	d.Command = allowedDiagnosticLabel(d.Command, "unknown route.get4 route.get6 route.add4 route.add6 route.delete4 route.delete6 route.other netstat.inet netstat.inet6 netstat.other ps ifconfig dscl dseditgroup codesign launchctl otool")
	for _, field := range []*string{&d.Interface, &d.ExpectedInterface, &d.ActualInterface} {
		if !diagnosticInterface.MatchString(*field) {
			*field = ""
		}
	}
	if d.ExitCode != nil {
		n := *d.ExitCode
		d.ExitCode = &n
	}
	if d.RouteIndex != nil {
		n := *d.RouteIndex
		d.RouteIndex = &n
	}
	if d.PrefixBits != nil {
		n := *d.PrefixBits
		d.PrefixBits = &n
	}
	if d.Scoped != nil {
		n := *d.Scoped
		d.Scoped = &n
	}
	cleanup := d.Cleanup
	d.Cleanup = nil
	for i, entry := range cleanup {
		if i >= 33 {
			break
		}
		entry.Cleanup = nil
		d.Cleanup = append(d.Cleanup, sanitizeDiagnosticDetails(entry))
	}
	return d
}

func traceDetails(code string, value int64, d diagnosticDetails) {
	if diagnostics != nil {
		diagnostics.recordDetails(code, value, d)
	}
}

func diagnosticError(err error) diagnosticDetails {
	var failure *systemCommandFailure
	if errors.As(err, &failure) {
		return sanitizeDiagnosticDetails(failure.details)
	}
	d := diagnosticDetails{}
	var errno syscall.Errno
	if errors.As(err, &errno) {
		d.Errno = int(errno)
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		process := diagnosticProcessExit(exit.ProcessState)
		d.ExitCode, d.Signal = process.ExitCode, process.Signal
	}
	return d
}

func diagnosticProcessExit(state *os.ProcessState) diagnosticDetails {
	d := diagnosticDetails{}
	if state != nil {
		n := state.ExitCode()
		d.ExitCode = &n
		if status, ok := state.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			d.Signal = int(status.Signal())
		}
	}
	return d
}

type sessionExitDiagnostics struct {
	stage           string
	first           *diagnosticDetails
	cleanupFailures int
	stopFailed      bool
	cleanup         []diagnosticDetails
	started         time.Time
	emit            func(string, int64, diagnosticDetails)
}

func newSessionExitDiagnostics() *sessionExitDiagnostics {
	return &sessionExitDiagnostics{stage: "control", started: time.Now(), emit: traceDetails}
}

func (d *sessionExitDiagnostics) capture(reason string, err error, extra diagnosticDetails) {
	if d.first != nil {
		return
	}
	fields := diagnosticError(err)
	fields.Stage = d.stage
	fields.Check = fields.Reason
	fields.Reason = reason
	fields.Interface = extra.Interface
	fields.ExpectedInterface = extra.ExpectedInterface
	fields.ActualInterface = extra.ActualInterface
	fields.GatewayChanged = extra.GatewayChanged
	if extra.Reason != "" {
		fields.Check = extra.Reason
	}
	fields.RouteIndex, fields.Scoped = extra.RouteIndex, extra.Scoped
	fields.Family, fields.PrefixBits = extra.Family, extra.PrefixBits
	fields.HTTPStatus = extra.HTTPStatus
	if extra.ExitCode != nil {
		fields.ExitCode = extra.ExitCode
	}
	if extra.Signal != 0 {
		fields.Signal = extra.Signal
	}
	if extra.DurationMS != 0 {
		fields.DurationMS = extra.DurationMS
	}
	if extra.TimeoutMS != 0 {
		fields.TimeoutMS = extra.TimeoutMS
	}
	if extra.Errno != 0 {
		fields.Errno = extra.Errno
	}
	fields = sanitizeDiagnosticDetails(fields)
	d.first = &fields
	d.emit("session.exit_first", 0, fields)
}

func (d *sessionExitDiagnostics) fail(reason string, err error) error {
	d.capture(reason, err, diagnosticDetails{})
	return err
}

func (d *sessionExitDiagnostics) beforeCleanup(primary error) {
	if d.first == nil {
		reason := "success"
		if primary != nil {
			reason = "operation_failed"
		}
		d.capture(reason, primary, diagnosticDetails{})
	}
}

// Called directly by defer: preserve a panic as the first cause without ever
// persisting its arbitrary payload. Cleanup and the original panic still run.
func (d *sessionExitDiagnostics) unwind(primary *error, cleanup func()) {
	if value := recover(); value != nil {
		d.capture("panic", nil, diagnosticDetails{})
		*primary = errors.New("分流会话异常结束，请导出诊断。")
		defer func() { panic(value) }()
	} else {
		d.beforeCleanup(*primary)
	}
	cleanup()
}

func (d *sessionExitDiagnostics) complete(result *error) {
	if value := recover(); value != nil {
		d.capture("panic", nil, diagnosticDetails{})
		d.finish(*result)
		panic(value)
	}
	d.finish(*result)
}

func (d *sessionExitDiagnostics) finish(result error) {
	d.beforeCleanup(result)
	fields := *d.first
	fields.CleanupFailures = d.cleanupFailures
	fields.StopFailed = d.stopFailed
	fields.Cleanup = d.cleanup
	d.emit("session.exit_final", time.Since(d.started).Milliseconds(), fields)
}

func (d *sessionExitDiagnostics) cleanupEvent(code string, value int64, fields diagnosticDetails) {
	d.emit(code, value, fields)
	if len(d.cleanup) < 33 {
		d.cleanup = append(d.cleanup, sanitizeDiagnosticDetails(fields))
	}
}
