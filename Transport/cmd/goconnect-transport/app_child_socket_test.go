package main

// Shared by the external signed client and the same-process control.
// Neither client supplies a process ID or executable path to the core.
import (
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"testing"
	"time"

	"golang.org/x/net/proxy"
)

func requestAppChild(t *testing.T, destination string) {
	t.Helper()
	if os.Getenv("GOCONNECT_APP_CHILD_UDP") == "1" {
		control, relay, err := liveUDPRelay(os.Getenv("GOCONNECT_APP_CHILD_SOCKS"))
		if err != nil {
			t.Fatal(err)
		}
		defer control.Close()
		defer relay.Close()
		address := net.ParseIP(destination).To4()
		if address == nil {
			t.Fatal("IPv4 fixture address required")
		}
		packet := append([]byte{0, 0, 0, 1}, address...)
		packet = binary.BigEndian.AppendUint16(packet, 8080)
		packet = append(packet, []byte("child")...)
		relay.SetDeadline(time.Now().Add(5 * time.Second))
		if _, err = relay.Write(packet); err != nil {
			t.Fatal(err)
		}
		buffer := make([]byte, 2048)
		n, err := relay.Read(buffer)
		if err != nil || n < 10 {
			t.Fatalf("UDP fixture response: %d %v", n, err)
		}
		fmt.Println("APP_CHILD_BODY=" + string(buffer[10:n]))
		return
	}
	dialer, err := proxy.SOCKS5("tcp", os.Getenv("GOCONNECT_APP_CHILD_SOCKS"), nil, &net.Dialer{Timeout: 3 * time.Second})
	if err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{DialContext: dialer.(proxy.ContextDialer).DialContext, DisableKeepAlives: true}}
	r, err := client.Get("http://" + net.JoinHostPort(destination, "8080"))
	if err != nil {
		t.Fatal(err)
	}
	defer r.Body.Close()
	body, err := io.ReadAll(r.Body)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Println("APP_CHILD_BODY=" + string(body))
}

func liveUDPRelay(socks string) (net.Conn, net.Conn, error) {
	control, err := net.DialTimeout("tcp", socks, time.Second)
	if err != nil {
		return nil, nil, err
	}
	control.SetDeadline(time.Now().Add(2 * time.Second))
	fail := func(err error) (net.Conn, net.Conn, error) { control.Close(); return nil, nil, err }
	control.Write([]byte{5, 1, 0})
	reply := make([]byte, 2)
	if _, err = io.ReadFull(control, reply); err != nil {
		return fail(err)
	}
	control.Write([]byte{5, 3, 0, 1, 0, 0, 0, 0, 0, 0})
	reply = make([]byte, 10)
	if _, err = io.ReadFull(control, reply); err != nil {
		return fail(err)
	}
	if reply[1] != 0 || reply[3] != 1 {
		return fail(fmt.Errorf("unexpected UDP relay"))
	}
	relay, err := net.Dial("udp", net.JoinHostPort(net.IP(reply[4:8]).String(), strconv.Itoa(int(binary.BigEndian.Uint16(reply[8:])))))
	if err != nil {
		return fail(err)
	}
	control.SetDeadline(time.Time{})
	return control, relay, nil
}
