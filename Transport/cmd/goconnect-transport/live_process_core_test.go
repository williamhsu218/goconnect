package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// Only the dedicated four-case driver passes an open, private socket. The
// ordinary Go suite never asks for privileges. The caller and probes stay at
// the user's UID in both cases.
func startLiveProcessCore(t *testing.T, runtime, dir string, config map[string]any) *http.Client {
	t.Helper()
	client := &http.Client{Timeout: time.Second, Transport: &http.Transport{Proxy: nil}}
	if fd := os.Getenv("GOCONNECT_TEST_LIVE_FD"); fd != "" {
		if os.Geteuid() == 0 {
			t.Fatal("the test process must not run as root")
		}
		n, err := strconv.Atoi(fd)
		if err != nil || n < 3 {
			t.Fatal("invalid test channel")
		}
		dup, err := unix.Dup(n)
		if err != nil {
			t.Fatal(err)
		}
		file := os.NewFile(uintptr(dup), "isolated live fixture")
		conn, err := net.FileConn(file)
		file.Close()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		if _, ok := conn.(*net.UnixConn); !ok {
			t.Fatal("local test channel required")
		}
		channel := &liveFixtureChannel{conn: conn, enc: json.NewEncoder(conn), dec: json.NewDecoder(conn), dir: dir}
		if _, err = channel.exchange("start", t.Name(), config); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			out, err := channel.exchange("stop", "", nil)
			if err != nil {
				t.Error(err)
			}
			if t.Failed() {
				t.Log(out.Body)
			}
		})
		client.Transport = channel
		return client
	}
	data, err := json.Marshal(config)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "config.json")
	if err = os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	log, err := os.Create(filepath.Join(dir, "core.log"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { log.Close() })
	core := exec.Command(filepath.Join(runtime, "bin/mihomo"), "-d", dir, "-f", path)
	core.Stdout, core.Stderr = log, log
	if err = core.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { core.Process.Kill(); core.Wait() })
	return client
}

// A synchronous transport for the same coreSnapshot, liveRulesReady and
// handleLiveCommand requests. No test command is sent to a TCP controller.
type liveFixtureChannel struct {
	conn net.Conn
	enc  *json.Encoder
	dec  *json.Decoder
	dir  string
}

type liveFixtureResponse struct {
	Status int
	Body   string
}

func (f *liveFixtureChannel) exchange(method, path string, config map[string]any) (out liveFixtureResponse, err error) {
	msg := map[string]any{"method": method, "path": path}
	if config != nil {
		msg["config"] = config
	}
	if method == "start" || method == http.MethodPut {
		data, e := os.ReadFile(filepath.Join(f.dir, liveRulesFile))
		if e != nil {
			return out, e
		}
		msg["rules"] = string(data)
	}
	if err = f.conn.SetDeadline(time.Now().Add(8 * time.Second)); err != nil {
		return
	}
	if err = f.enc.Encode(msg); err != nil {
		return
	}
	if err = f.dec.Decode(&out); err != nil {
		return
	}
	if out.Status < 100 || out.Status > 599 {
		err = fmt.Errorf("isolated core rejected %s: %s", method, out.Body)
	}
	return
}

func (f *liveFixtureChannel) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Body != nil {
		defer req.Body.Close()
	}
	if req.URL.Hostname() != "127.0.0.1" || req.URL.RawQuery != "" || req.Body != nil {
		return nil, errors.New("unexpected fixture request")
	}
	if err := req.Context().Err(); err != nil {
		return nil, err
	}
	result, err := f.exchange(req.Method, req.URL.Path, nil)
	if err != nil {
		return nil, err
	}
	return &http.Response{Request: req, StatusCode: result.Status, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(result.Body))}, nil
}
