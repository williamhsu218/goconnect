package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Signed stand-ins perform real socket operations. No production App, TUN,
// system DNS, route or service installation is touched by this acceptance.
func TestLiveNativeAppChildProcess(t *testing.T) {
	role := os.Getenv("GOCONNECT_APP_CHILD_ROLE")
	if role == "" {
		t.Skip("isolated subprocess entry")
	}
	if role == "parent" {
		child := os.Getenv("GOCONNECT_APP_CHILD_EXECUTABLE")
		args := []string{"-test.run=^TestLiveNativeAppChildProcess$"}
		command := exec.Command(child, args...)
		if os.Getenv("GOCONNECT_APP_CHILD_SHELL") == "1" {
			command = exec.Command("/bin/sh", "-c", "\"$1\" -test.run=^TestLiveNativeAppChildProcess$; wait", "probe", child)
		}
		command.Env = append(os.Environ(), "GOCONNECT_APP_CHILD_ROLE=child")
		command.Stdout = os.Stdout
		command.Stderr = os.Stderr
		if os.Getenv("GOCONNECT_APP_CHILD_DETACH") == "1" {
			command.Env = append(command.Env, "GOCONNECT_APP_CHILD_DELAY=1")
			if err := command.Start(); err != nil {
				t.Fatal(err)
			}
			return
		}
		if err := command.Run(); err != nil {
			t.Fatal(err)
		}
		return
	}
	if role != "child" {
		t.Fatal("invalid isolated role")
	}
	if os.Getenv("GOCONNECT_APP_CHILD_DELAY") == "1" {
		time.Sleep(1500 * time.Millisecond)
	}
	requestAppChild(t, os.Getenv("GOCONNECT_APP_CHILD_ADDRESS"))
}

func nativeChildFixture(t *testing.T, diagnostic string) (root, other, child, unsigned, newChild string) {
	t.Helper()
	identity := os.Getenv("GOCONNECT_APP_CHILD_SIGN_IDENTITY")
	if identity == "" {
		t.Skip("explicit local signing identity required for native signed child acceptance")
	}
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	root = filepath.Join(base, "Selected.app")
	other = filepath.Join(base, "Other.app")
	child = filepath.Join(base, "external", "v1", "child")
	newChild = filepath.Join(base, "external", "v2", "child")
	unsigned = filepath.Join(base, "external", "unsigned", "child")
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	content, err := os.ReadFile(self)
	if err != nil {
		t.Fatal(err)
	}
	client := content
	if diagnostic != "" {
		if client, err = os.ReadFile(diagnostic); err != nil {
			t.Fatal(err)
		}
	}
	for _, path := range []string{filepath.Join(root, "Contents/MacOS/Parent"), filepath.Join(other, "Contents/MacOS/Parent"), child, newChild, unsigned} {
		if err = os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		payload := content
		if path == child || path == newChild || path == unsigned {
			payload = client
		}
		if err = os.WriteFile(path, payload, 0700); err != nil {
			t.Fatal(err)
		}
		if diagnostic != "" && (path == child || path == newChild) {
			// The driver signs only the control it built from the pinned source.
			// Never apply our team identity to caller-supplied executable bytes.
			requirement := `=anchor apple generic and certificate leaf[subject.OU] = "RX44JC39GB" and identifier "com.willhsu.GoConnect.NativeChildFixture"`
			cmd := exec.Command("/usr/bin/codesign", "--verify", "--strict", "-R"+requirement, path)
			if out, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("invalid signed control client: %v %s", err, out)
			}
			continue
		}
		signer := identity
		if path == unsigned {
			signer = "-"
		}
		command := exec.Command("/usr/bin/codesign", "--force", "--sign", signer, "--options", "runtime", "--timestamp=none", "--identifier", "com.willhsu.GoConnect.NativeChildFixture", path)
		if out, err := command.CombinedOutput(); err != nil {
			t.Fatalf("local fixture signature failed: %v %s", err, out)
		}
	}
	return
}

func nativeChildRequest(t *testing.T, executable, child, role string, f *addressPolicyCore, address string, extra ...string) string {
	t.Helper()
	command := exec.Command(executable, "-test.run=^TestLiveNativeAppChildProcess$")
	command.Env = append(os.Environ(), "GOCONNECT_APP_CHILD_ROLE="+role, "GOCONNECT_APP_CHILD_EXECUTABLE="+child,
		"GOCONNECT_APP_CHILD_SOCKS=127.0.0.1:"+strconv.Itoa(int(f.listed)), "GOCONNECT_APP_CHILD_ADDRESS="+address)
	command.Env = append(command.Env, extra...)
	if f.child.sameProcess {
		command.Env = append(command.Env, "GOCONNECT_TEST_CHILD_CONFIG="+f.child.config)
	}
	out, err := command.CombinedOutput()
	if err != nil {
		t.Fatalf("isolated process failed: %v %s", err, out)
	}
	want := childConnections{tcp: 1}
	for _, flag := range extra {
		if flag == "GOCONNECT_APP_CHILD_UDP=1" {
			want = childConnections{udp: 1}
		}
	}
	f.child.expected.add(want)
	if f.child.sameProcess {
		observed := identifiedConnections(out)
		f.child.observed.add(observed)
		if observed != want {
			t.Fatalf("missing native socket owner in same-process control (got %+v, want %+v)", observed, want)
		}
	}
	for _, line := range strings.Split(string(out), "\n") {
		if strings.HasPrefix(line, "APP_CHILD_BODY=") {
			return strings.TrimPrefix(line, "APP_CHILD_BODY=")
		}
	}
	t.Fatalf("missing real response: %s", out)
	return ""
}

func TestLiveNativeAppChildRouting(t *testing.T) {
	if os.Getenv("GOCONNECT_TEST_RUNTIME") == "" {
		t.Skip("packaged candidate runtime required")
	}
	runAppChildRouting(t, "")
}

// This independent control exercises the same rules on a real socket visible
// to its own process. It never substitutes for the cross-process test above.
func TestSameProcessAppChildRouting(t *testing.T) {
	diagnostic := os.Getenv("GOCONNECT_TEST_CHILD_CLIENT")
	if diagnostic == "" {
		t.Skip("explicit signed diagnostic client required")
	}
	if os.Geteuid() == 0 || os.Getenv("GOCONNECT_APP_CHILD_ROOT_LAUNCHER") != "" {
		t.Fatal("same-process diagnostics must remain unprivileged")
	}
	runAppChildRouting(t, diagnostic)
}

func runAppChildRouting(t *testing.T, diagnostic string) {
	t.Helper()
	root, other, child, unsigned, newChild := nativeChildFixture(t, diagnostic)
	var runs []*nativeChildRun
	newCore := func(t *testing.T, mode string, r routeRequest) *addressPolicyCore {
		t.Helper()
		run := &nativeChildRun{sameProcess: diagnostic != ""}
		runs = append(runs, run)
		return newAddressPolicyCore(t, mode, r, nil, "203.0.113.42", "203.0.113.42", addressPolicyOptions{child: run})
	}
	parent := filepath.Join(root, "Contents/MacOS/Parent")
	otherParent := filepath.Join(other, "Contents/MacOS/Parent")
	for _, mode := range []string{modeWhitelist, modeGlobal} {
		if t.Failed() && os.Getenv("GOCONNECT_APP_CHILD_ROOT_LAUNCHER") != "" {
			break // Do not repeat an authorization request after a failed group.
		}
		t.Run(mode, func(t *testing.T) {
			selected, fallback := "GoConnect", "OriginalNetwork"
			if mode == modeGlobal {
				selected, fallback = fallback, selected
			}
			r := routeRequest{AppPaths: []string{root}, processOwnerUID: uint32(os.Getuid())}
			f := newCore(t, mode, r)
			address := f.query(t, "native-child.example")
			cases := []struct {
				name, executable, child, role, want string
				extra                               []string
			}{
				{"signed-external-child", parent, child, "parent", selected, nil},
				{"same-file-independent", child, child, "child", fallback, nil},
				{"signed-external-child-udp", parent, child, "parent", selected + ":child", []string{"GOCONNECT_APP_CHILD_UDP=1"}},
				{"same-file-independent-udp", child, child, "child", fallback + ":child", []string{"GOCONNECT_APP_CHILD_UDP=1"}},
				{"other-app-same-team", otherParent, child, "parent", fallback, nil},
				{"new-version-path", parent, newChild, "parent", selected, nil},
				{"unsigned-child", parent, unsigned, "parent", fallback, nil},
				{"shared-shell", parent, child, "parent", fallback, []string{"GOCONNECT_APP_CHILD_SHELL=1"}},
				{"detached-parent-exit", parent, child, "parent", fallback, []string{"GOCONNECT_APP_CHILD_DETACH=1"}},
			}
			for _, c := range cases {
				t.Run(c.name, func(t *testing.T) {
					if got := nativeChildRequest(t, c.executable, c.child, c.role, f, address, c.extra...); got != c.want {
						t.Fatalf("actual exit %q, want %q", got, c.want)
					}
				})
			}
			t.Run("explicit-cli-still-works", func(t *testing.T) {
				r.AppPaths = append(r.AppPaths, child)
				g := newCore(t, mode, r)
				if got := nativeChildRequest(t, child, child, "child", g, g.query(t, "explicit-cli.example")); got != selected {
					t.Fatalf("explicit CLI exit %q, want %q", got, selected)
				}
			})
			if mode == modeWhitelist {
				t.Run("explicit-direct-wins", func(t *testing.T) {
					r.AppPaths = []string{root}
					r.DirectAppPaths = []string{child}
					g := newCore(t, mode, r)
					if got := nativeChildRequest(t, parent, child, "parent", g, g.query(t, "direct-cli.example")); got != "OriginalNetwork" {
						t.Fatalf("direct exclusion overridden: %q", got)
					}
				})
			}
		})
	}
	// The individual exit assertions remain separate from the evidence that
	// the core could identify socket owners. Each subtest has closed its core.
	got, want, err := checkChildOwnership(runs)
	t.Logf("identified socket owners: TCP %d/%d, UDP %d/%d", got.tcp, want.tcp, got.udp, want.udp)
	if err != nil {
		t.Error(err)
	}
	if os.Getenv("GOCONNECT_REQUIRE_CHILD_MATRIX") == "1" && want != (childConnections{17, 4}) {
		t.Error("incomplete child test matrix: require 17 TCP and 4 UDP requests")
	}
}

// Default-route cases can return the expected body even if the OS never
// exposed a single test socket. Require the child's native source annotation.
type childConnections struct{ tcp, udp int }

func (c *childConnections) add(more childConnections) {
	c.tcp += more.tcp
	c.udp += more.udp
}

type nativeChildRun struct {
	sameProcess        bool
	config             string
	expected, observed childConnections
}

var identifiedChild = regexp.MustCompile(`\[(TCP|UDP)\] 127\.0\.0\.1:[0-9]+\(child(?:, uid=[0-9]+)?\) --> [^[:space:]]+:8080 match `)

func identifiedConnections(log []byte) childConnections {
	var got childConnections
	for _, m := range identifiedChild.FindAllSubmatch(log, -1) {
		if string(m[1]) == "TCP" {
			got.tcp++
		} else {
			got.udp++
		}
	}
	return got
}

func checkChildOwnership(runs []*nativeChildRun) (childConnections, childConnections, error) {
	var want, got childConnections
	mismatch := false
	for _, run := range runs {
		want.add(run.expected)
		got.add(run.observed)
		mismatch = mismatch || run.expected != run.observed
	}
	if mismatch {
		return got, want, fmt.Errorf("socket ownership unconfirmed (TCP %d/%d, UDP %d/%d): check cross-process visibility; a default exit alone does not prove attribution", got.tcp, want.tcp, got.udp, want.udp)
	}
	return got, want, nil
}

func TestAppChildOwnershipEvidence(t *testing.T) {
	const log = `[TCP] 127.0.0.1:12001(child) --> native-child.example:8080 match Match using GoConnect
[UDP] 127.0.0.1:12002(child, uid=501) --> native-child.example:8080 match Match using OriginalNetwork
[TCP] 127.0.0.1:12003 --> native-child.example:8080 match Match using OriginalNetwork
[TCP] 127.0.0.1:12004(Parent) --> native-child.example:8080 match Match using GoConnect
[TCP] 127.0.0.1:12005(child) --> native-child.example:80 match Match using GoConnect
[UDP] 192.0.2.1:12006(child) --> native-child.example:8080 match Match using GoConnect`
	both := childConnections{tcp: 1, udp: 1}
	got := identifiedConnections([]byte(log))
	if got != both {
		t.Fatalf("expected only the two local client connections, got %+v", got)
	}
	if _, _, err := checkChildOwnership([]*nativeChildRun{{expected: both, observed: got}}); err != nil {
		t.Fatal(err)
	}
	for name, runs := range map[string][]*nativeChildRun{
		"default-only": {{expected: both}},
		"missing-udp":  {{expected: both, observed: childConnections{tcp: 1}}},
		"extra-entry":  {{expected: both, observed: childConnections{tcp: 2, udp: 1}}},
		// Matching totals must not let one core supply another core's proof.
		"wrong-core": {{expected: both}, {expected: both, observed: childConnections{tcp: 2, udp: 2}}},
	} {
		t.Run(name, func(t *testing.T) {
			if _, _, err := checkChildOwnership(runs); err == nil {
				t.Error("accepted incomplete or inconsistent socket-owner evidence")
			}
		})
	}
}
