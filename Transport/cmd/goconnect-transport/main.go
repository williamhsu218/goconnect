package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"goconnect.local/transport/internal/bridge"
)

var outputMu sync.Mutex

func emit(value any) {
	outputMu.Lock()
	defer outputMu.Unlock()
	_ = json.NewEncoder(os.Stdout).Encode(value)
}
func fail(message string) { emit(map[string]any{"event": "error", "message": message}) }

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "GoConnectTransport: session | pipe | route | version")
		os.Exit(2)
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	var err error
	if os.Args[1] == "service-run" {
		defer startRootDiagnostics("service")()
	}
	if os.Args[1] == "service-worker" {
		defer startRootDiagnostics("worker")()
	}
	switch os.Args[1] {
	case "version":
		fmt.Println("GoConnectTransport " + transportVersion)
	case "service-identity":
		if len(os.Args) != 2 {
			err = errors.New("unexpected service identity argument")
		} else {
			emit(selectedServiceNamespace)
		}
	case "test-host-status":
		if len(os.Args) != 2 {
			err = errors.New("unexpected test host status argument")
		} else {
			emit(testHostStatus(ctx))
		}
	case "service-diagnostics":
		err = serviceDiagnostics()
	case "service-status", "service-recover":
		if len(os.Args) != 2 {
			err = errors.New("unexpected service argument")
		} else {
			emit(serviceStatus(os.Args[1] == "service-recover"))
		}
	case "recovery-path":
		if len(os.Args) != 2 {
			err = errors.New("unexpected recovery path argument")
		} else {
			err = reportRecoveryPath(ctx)
		}
	case "service-install":
		if len(os.Args) != 3 {
			err = errors.New("missing local user")
		} else {
			err = installNetworkService(os.Args[2])
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
		}
	case "service-uninstall":
		err = uninstallNetworkService()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
		}
	case "service-run":
		err = runNetworkService(ctx)
	case "service-worker":
		err = serviceWorker(ctx, os.Args[2:])
	case "service-route":
		if len(os.Args) != 3 {
			err = errors.New("missing session")
		} else {
			err = serviceRoute(ctx, os.Args[2])
		}
	case "subscription-import":
		err = subscriptionCommand(ctx, true)
	case "subscription-fetch":
		err = subscriptionCommand(ctx, false)
	case "subscription-file":
		err = subscriptionFileCommand(ctx)
	case "rule-set-fetch":
		err = ruleSetFetchCommand(ctx)
	case "proxy-front":
		err = proxyFrontSession(ctx)
	case "company-test":
		err = companyTestCommand(ctx, false)
	case "company-test-preflight":
		err = companyTestCommand(ctx, true)
	case "company-hook":
		err = errors.New("separate company VPN sessions are disabled")
	case "subscription-session":
		err = subscriptionSession(ctx)
	case "cli-probe":
		err = cliProbeCommand(ctx)
	case "public-ip":
		err = publicIPCommand(ctx)
	case "session":
		err = session(ctx)
	case "routing-check":
		err = errors.New("legacy PF routing is disabled")
	case "routing-probe":
		err = routingProbe(ctx, os.Args[2:])
	case "pipe":
		err = packetPipe(ctx)
	case "route":
		err = errors.New("legacy PF routing is disabled")
	case "config-check":
		if len(os.Args) != 3 {
			err = errors.New("missing session")
		} else {
			err = checkConfig(os.Args[2])
		}
	default:
		err = errors.New("unknown command")
	}
	if err != nil {
		trace("process.failed", 1)
		if diagnostics != nil {
			diagnostics.close()
		}
		os.Exit(1)
	}
}

type request struct {
	Server            string `json:"server"`
	Username          string `json:"username"`
	Password          string `json:"password"`
	Group             string `json:"group"`
	Token             string `json:"token"`
	OpenConnectPath   string `json:"openconnectPath"`
	CAFile            string `json:"caFile,omitempty"`
	CompanySocket     string `json:"companySocket,omitempty"`
	CompanyProxyPort  uint16 `json:"companyProxyPort,omitempty"`
	CompanyProxyToken string `json:"companyProxyToken,omitempty"`
}

func (r request) validate() error {
	u, err := url.Parse(r.Server)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return errors.New("invalid server")
	}
	if r.Username == "" || r.Password == "" || len(r.Token) < 32 || len(r.Token) > 200 {
		return errors.New("missing credential")
	}
	for _, value := range []string{r.Server, r.Username, r.Group, r.Password} {
		if strings.ContainsAny(value, "\x00\r\n") {
			return errors.New("invalid input")
		}
	}
	if !filepath.IsAbs(r.OpenConnectPath) {
		return errors.New("invalid executable")
	}
	return validateCompanyTransportRequest(r)
}

func shellQuote(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }

func session(parent context.Context) error {
	reader := bufio.NewReader(io.LimitReader(os.Stdin, 65536))
	line, err := reader.ReadBytes('\n')
	if err != nil {
		fail("无法读取连接配置。")
		return err
	}
	var r request
	if err = json.Unmarshal(line, &r); err != nil {
		fail("连接配置无效。")
		return err
	}
	if err = r.validate(); err != nil {
		if errors.Is(err, errCompanySocketOccupied) {
			fail("公司连接的本地通道尚未清理，已阻止重连。请导出诊断后处理。")
		} else {
			fail("请检查服务器地址和账号信息。")
		}
		return err
	}
	self, err := os.Executable()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	// Keeping stdin open is the lifetime lease from the GUI. EOF means stop.
	go func() { _, _ = io.Copy(io.Discard, reader); cancel() }()
	args := []string{"--protocol=anyconnect", "--verbose", "--non-inter", "--passwd-on-stdin", "--reconnect-timeout=" + strconv.Itoa(reconnectTimeoutSeconds), "--script-tun", "--script", "exec " + shellQuote(self) + " pipe", "--user", r.Username}
	if r.CompanySocket != "" {
		args = append(args, "--no-dtls", "--proxy-auth=basic", "--proxy", companyProxyURL(r.CompanyProxyPort, r.CompanyProxyToken))
	}
	if r.Group != "" {
		args = append(args, "--authgroup", r.Group)
	}
	ca := r.CAFile
	if ca == "" {
		candidate := filepath.Join(filepath.Dir(r.OpenConnectPath), "..", "share", "cacert.pem")
		if _, e := os.Stat(candidate); e == nil {
			ca = candidate
		}
	}
	if ca != "" {
		args = append(args, "--cafile", ca)
	}
	args = append(args, "--", r.Server)
	cmd := exec.Command(r.OpenConnectPath, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Env = []string{"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=C", "GOCONNECT_TOKEN=" + r.Token, "GOCONNECT_OWNER_PID=" + strconv.Itoa(os.Getpid())}
	if r.CompanySocket != "" {
		cmd.Env = append(cmd.Env, "GOCONNECT_COMPANY_SOCKET="+r.CompanySocket)
	}
	cmd.Stdin = strings.NewReader(r.Password + "\n")
	stdout, stdoutWrite, err := os.Pipe()
	if err != nil {
		return err
	}
	defer stdout.Close()
	defer stdoutWrite.Close()
	stderr, stderrWrite, err := os.Pipe()
	if err != nil {
		return err
	}
	defer stderr.Close()
	defer stderrWrite.Close()
	cmd.Stdout = stdoutWrite
	cmd.Stderr = stderrWrite
	if err = cmd.Start(); err != nil {
		fail("无法启动 OpenConnect。")
		return err
	}
	stdoutWrite.Close()
	stderrWrite.Close()
	emitCoreDiagnostic("openconnect.started", cmd.Process.Pid)
	emitCoreDiagnostic("openconnect.reconnect_timeout_seconds", reconnectTimeoutSeconds)
	r.Password = ""
	line = nil
	var readers sync.WaitGroup
	readers.Add(2)
	ready := make(chan struct{}, 1)
	var diagnosticMu sync.Mutex
	var recovery transportRecovery
	recoveryEvent := func(event string) {
		if event == "" || ctx.Err() != nil {
			return
		}
		if event == "recovery_expired" {
			emitCoreDiagnostic("openconnect.recovery_expired", int(transportRecoveryLimit.Seconds()))
			fail("隧道持续无法恢复，已结束本次连接。")
			cancel()
			return
		}
		emitCoreDiagnostic("openconnect."+event, 0)
		emit(map[string]any{"event": event})
	}
	seen := make(map[string]int)
	observeCoreLine := func(line string) {
		diagnosticMu.Lock()
		defer diagnosticMu.Unlock()
		for _, d := range classifyOpenConnect(line) {
			// State transitions must precede diagnostic deduplication: a second
			// outage can have exactly the same DPD and keepalive values.
			recoveryEvent(recovery.observe(d.Code, time.Now()))
			if value, exists := seen[d.Code]; exists && value == d.Value {
				continue
			}
			seen[d.Code] = d.Value
			emitCoreDiagnostic(d.Code, d.Value)
			if d.Code == "openconnect.certificate_failed" {
				fail("服务器证书校验未通过。请确认服务器地址或配置受信任的证书。")
				cancel()
			}
			if d.Code == "openconnect.authentication_failed" {
				fail("身份认证失败，请检查账号、密码和连接组。")
				cancel()
			}
		}
	}
	go func() {
		defer readers.Done()
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 4096), 1<<20)
		for scanner.Scan() {
			var event map[string]any
			if json.Unmarshal(scanner.Bytes(), &event) == nil && event["event"] != nil {
				if event["event"] == "ready" {
					select {
					case ready <- struct{}{}:
					default:
					}
				}
				emit(event)
			} else {
				// OpenConnect writes informational timing lines to stdout;
				// errors go to stderr. Both pass through the same allowlist.
				observeCoreLine(scanner.Text())
			}
		}
		if scanner.Err() != nil {
			emitCoreDiagnostic("openconnect.output_incomplete", 1)
		}
	}()
	go func() {
		defer readers.Done()
		scanner := bufio.NewScanner(stderr)
		scanner.Buffer(make([]byte, 4096), 1<<20)
		for scanner.Scan() {
			observeCoreLine(scanner.Text())
		}
		if scanner.Err() != nil {
			emitCoreDiagnostic("openconnect.output_incomplete", 1)
		}
	}()
	ended := make(chan error, 1)
	go func() {
		err := cmd.Wait()
		// os.Pipe readers are owned here, so Wait cannot close them before
		// the final reason is consumed. Bound draining for orphaned children.
		drained := make(chan struct{})
		go func() { readers.Wait(); close(drained) }()
		select {
		case <-drained:
		case <-time.After(2 * time.Second):
			stdout.Close()
			stderr.Close()
			<-drained
			emitCoreDiagnostic("openconnect.output_incomplete", 1)
		}
		emitCoreDiagnostic("openconnect.exit_code", cmd.ProcessState.ExitCode())
		if status, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			emitCoreDiagnostic("openconnect.exit_signal", int(status.Signal()))
		}
		ended <- err
	}()
	timer := time.NewTimer(75 * time.Second)
	defer timer.Stop()
	recoveryTick := time.NewTicker(time.Second)
	defer recoveryTick.Stop()
	for {
		select {
		case <-recoveryTick.C:
			diagnosticMu.Lock()
			if recovery.expire(time.Now()) {
				recoveryEvent("recovery_expired")
			}
			diagnosticMu.Unlock()
		case <-ready:
			emitCoreDiagnostic("openconnect.ready", 0)
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
		case err = <-ended:
			ended <- err
			if cleanupErr := stopSessionChild(cmd, ended, r.CompanySocket); cleanupErr != nil {
				fail("VPN 子进程或本地通道尚未完成清理，请导出诊断。")
				return cleanupErr
			}
			if ctx.Err() == nil {
				emitCoreDiagnostic("openconnect.unexpected_exit", 0)
			}
			if ctx.Err() == nil && err != nil {
				fail("VPN 隧道未能建立或已中断。请核对认证方式和网络。")
			}
			emit(map[string]any{"event": "stopped"})
			return err
		case <-timer.C:
			emitCoreDiagnostic("openconnect.connect_timeout", 75)
			fail("连接超时，请检查服务器和网络。")
			cancel()
		case <-ctx.Done():
			if err := stopSessionChild(cmd, ended, r.CompanySocket); err != nil {
				fail("VPN 进程或本地通道未完成清理，请导出诊断后处理；未自动重启。")
				return err
			}

			emit(map[string]any{"event": "stopped"})
			return nil
		}
	}
}

func packetPipe(parent context.Context) error {
	fd, err := strconv.Atoi(os.Getenv("VPNFD"))
	if err != nil || fd < 3 {
		return errors.New("invalid VPNFD")
	}
	file := os.NewFile(uintptr(fd), "vpn-packet-channel")
	if file == nil {
		return errors.New("missing VPNFD")
	}
	defer file.Close()
	channel, err := net.FileConn(file)
	if err != nil {
		return err
	}
	defer channel.Close()
	_ = file.Close()
	var addresses, dns []netip.Addr
	for _, key := range []string{"INTERNAL_IP4_ADDRESS", "INTERNAL_IP6_ADDRESS"} {
		value := strings.Split(os.Getenv(key), "/")[0]
		if address, err := netip.ParseAddr(value); err == nil {
			addresses = append(addresses, address)
		}
	}
	for _, key := range []string{"INTERNAL_IP4_DNS", "INTERNAL_IP6_DNS"} {
		for _, value := range strings.Fields(os.Getenv(key)) {
			if address, err := netip.ParseAddr(value); err == nil {
				dns = append(dns, address)
			}
		}
	}
	if os.Getenv("GOCONNECT_COMPANY_SOCKET") != "" {
		hasIPv4 := false
		for _, address := range addresses {
			if address.Is4() {
				hasIPv4 = true
			}
		}
		if !hasIPv4 {
			return errors.New("company connection requires assigned IPv4 address")
		}
	}
	mtu, _ := strconv.Atoi(os.Getenv("INTERNAL_IP4_MTU"))
	if mtu == 0 {
		mtu = 1400
	}
	stack, err := bridge.New(addresses, dns, mtu)
	if err != nil {
		return err
	}
	defer stack.Close()
	token := os.Getenv("GOCONNECT_TOKEN")
	if len(token) < 32 {
		return errors.New("missing token")
	}
	companySocket := os.Getenv("GOCONNECT_COMPANY_SOCKET")
	listener, err := companyTransportListener(companySocket)
	if err != nil {
		return err
	}
	defer listener.Close()
	if companySocket != "" {
		defer os.Remove(companySocket)
	}
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	packetDiagnostics := bridge.NewDiagnostics(ctx, func(observation bridge.Observation) {
		emit(map[string]any{"event": "bridge_diagnostic", "bridge": observation})
	})
	stack.Observe = packetDiagnostics.Observe
	var socksDialer bridge.Dialer = stack
	var tcpDrainIdleTimeout time.Duration
	if companySocket != "" {
		socksDialer = companyLiteralDialer{stack}
		tcpDrainIdleTimeout = companyTCPDrainIdleTimeout
	}
	go func() {
		_ = (&bridge.SOCKSServer{Dialer: socksDialer, Token: token, Observe: packetDiagnostics.Observe, TCPDrainIdleTimeout: tcpDrainIdleTimeout}).Serve(ctx, listener)
		cancel()
	}()
	gateway := os.Getenv("VPNGATEWAY")
	remoteNetworks, remoteExcluded, err := advertisedRemoteNetworks(os.Getenv)
	if err != nil {
		return err
	}
	readyEvent := map[string]any{"event": "ready", "addresses": addresses, "dns": dns, "gateway": gateway, "remoteNetworks": remoteNetworks, "remoteExcluded": remoteExcluded}
	if companySocket == "" {
		readyEvent["port"] = listener.Addr().(*net.TCPAddr).Port
	} else {
		started, e := companyProcessStartTime(os.Getpid())
		if e != nil {
			return e
		}
		readyEvent["companySocket"] = companySocket
		readyEvent["companyPID"] = os.Getpid()
		readyEvent["companyStartTime"] = started
	}
	emit(readyEvent)
	owner, _ := strconv.Atoi(os.Getenv("GOCONNECT_OWNER_PID"))
	go func() {
		tick := time.NewTicker(time.Second)
		defer tick.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
				if owner <= 1 || syscall.Kill(owner, 0) != nil {
					cancel()
					return
				}
				emit(map[string]any{"event": "stats", "received": stack.Received.Load(), "sent": stack.Sent.Load()})
			}
		}
	}()
	return stack.Pump(ctx, channel)
}
