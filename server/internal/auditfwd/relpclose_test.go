package auditfwd

import (
	"bufio"
	"context"
	"net"
	"strings"
	"testing"
)

// A collector that closes the connection before answering the RELP open is
// the collector closing it as soon as it was opened.
func TestRELPClosedBeforeTheOpenIsAnswered(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		nc, err := ln.Accept()
		if err != nil {
			return
		}
		_, _ = readRelp(bufio.NewReader(nc))
		_ = nc.Close()
	}()
	d := Destination{Transport: RELP, Host: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port}
	_, err = dial(context.Background(), d)
	if err == nil || !strings.Contains(describe(d, err), "closed the connection as soon as it was opened") {
		t.Fatalf("closed before the answer: %v", err)
	}
}

// A server close that arrives with the answer to the open is seen before the
// connection is used again, not after a message is lost to it.
func TestARelpConnectionWithAServerCloseWaitingIsNotAlive(t *testing.T) {
	a, b := net.Pipe()
	defer a.Close()
	defer b.Close()
	go func() {
		_, _ = readRelp(bufio.NewReader(b))
		both := append(relpFrame(1, "rsp", []byte("200 OK\ncommands=syslog")), relpFrame(0, "serverclose", nil)...)
		_, _ = b.Write(both)
	}()
	s := &relpSession{nc: a, br: bufio.NewReader(a)}
	if err := s.open(); err != nil {
		t.Fatal(err)
	}
	if (&conn{nc: a, relp: s}).alive() {
		t.Fatal("a connection with a serverclose waiting was reported alive")
	}
}
