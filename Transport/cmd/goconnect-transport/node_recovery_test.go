package main

import (
	"bufio"
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestNodeLeaseAcceptsOnlyFixedRenewalAndStillCancelsOnEOF(t *testing.T) {
	for _, tc := range []struct {
		input string
		count int
	}{
		{"{}\nGET /configs\nrenew-upstream invalid\nrenew-upstream", 0},
		{"renew-upstream\nrenew-upstream\n", 1},
		{strings.Repeat("x", 80) + "\nrenew-upstream\n", 0},
	} {
		ctx, cancel := context.WithCancel(context.Background())
		renew := make(chan struct{}, 1)
		readNodeLease(bufio.NewReaderSize(strings.NewReader(tc.input), 64), renew, cancel)
		if ctx.Err() == nil || len(renew) != tc.count {
			t.Fatal("unexpected command or lease state")
		}
	}
}

func TestNodeRenewalNeverFollowsRedirectsOrAcceptsHTTP200(t *testing.T) {
	token := strings.Repeat("fixture", 6)
	var requests atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("redirect followed")
		w.WriteHeader(http.StatusNoContent)
	}))
	defer other.Close()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if r.Method != "PUT" || r.URL.RequestURI() != "/configs?force=false" || r.Header.Get("Authorization") != "Bearer "+token || string(body) != "{}" {
			t.Error("expected fixed authenticated reload of existing config")
		}
		switch requests.Add(1) {
		case 1:
			http.Redirect(w, r, other.URL, http.StatusTemporaryRedirect)
		case 2:
			w.WriteHeader(http.StatusOK)
		case 3:
			w.WriteHeader(http.StatusUnauthorized)
		default:
			w.WriteHeader(http.StatusNoContent)
		}
	}))
	defer server.Close()
	port := uint16(server.Listener.Addr().(*net.TCPAddr).Port)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	for _, want := range []bool{false, false, false, true} {
		if got := reloadNodeAdapter(ctx, port, token); got != want {
			t.Fatalf("got %v, want %v", got, want)
		}
	}
	cancel()
	if reloadNodeAdapter(ctx, port, token) || requests.Load() != 4 {
		t.Fatal("cancelled lease accepted")
	}
}

func TestNodeRenewalLimiter(t *testing.T) {
	var l renewalLimiter
	now := time.Now()
	if !l.allow(now) || l.allow(now.Add(299*time.Second)) || !l.allow(now.Add(300*time.Second)) || l.allow(now.Add(time.Hour)) {
		t.Fatal("renewal frequency or limit incorrect")
	}
}
