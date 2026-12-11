package auditfwd

import (
	"bufio"
	"context"
	"crypto/tls"
	"net"
	"strings"
	"sync/atomic"
	"testing"
)

func TestRelpFrame(t *testing.T) {
	if got := string(relpFrame(1, "open", []byte("a=b"))); got != "1 open 3 a=b\n" {
		t.Errorf("open frame %q", got)
	}
	if got := string(relpFrame(7, "close", nil)); got != "7 close 0\n" {
		t.Errorf("close frame %q", got)
	}
}

func TestReadRelp(t *testing.T) {
	for _, c := range []struct {
		in      string
		ok      bool
		txnr    int
		command string
		bad     bool
	}{
		{in: "1 rsp 6 200 OK\n", ok: true, txnr: 1, command: "rsp"},
		{in: "2 rsp 37 200 OK\nrelp_version=1\ncommands=syslog\n", ok: true, txnr: 2, command: "rsp"},
		{in: "3 rsp 6 500 NO\n", txnr: 3, command: "rsp"},
		{in: "0 serverclose 0\n", txnr: 0, command: "serverclose"},
		{in: "x rsp 0\n", bad: true},
		{in: "1 rsp 99999999 \n", bad: true},
		{in: "1 rsp 6 200 OKX", bad: true},
		{in: "", bad: true},                        // nothing at all
		{in: "1 ", bad: true},                      // ends after the transaction number
		{in: "1 rsp", bad: true},                   // ends in the command
		{in: "1 rsp 123456789012345 x", bad: true}, // a length that is too long
		{in: "1 rsp 6", bad: true},                 // ends in the length
		{in: "1 rsp 6 200", bad: true},             // the data is cut short
		{in: "1 rsp 6 200 OK", bad: true},          // no line feed after the data
		{in: "1 rsp 5\n", bad: true},               // a length without data
	} {
		r, err := readRelp(bufio.NewReader(strings.NewReader(c.in)))
		if c.bad {
			if err == nil {
				t.Errorf("%q: no error", c.in)
			}
			continue
		}
		if err != nil || r.txnr != c.txnr || r.command != c.command || r.ok() != c.ok {
			t.Errorf("%q: %+v, %v", c.in, r, err)
		}
	}
}

// relpCollector is a RELP receiver on loopback.
type relpCollector struct {
	ln       net.Listener
	msgs     chan string
	cmds     chan string
	nackNext atomic.Int32 // syslog commands to refuse before accepting
	hangUp   atomic.Int32 // syslog commands after which the collector closes the connection unanswered
}

func newRelpCollector(t *testing.T, cfg *tls.Config) *relpCollector {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	if cfg != nil {
		ln = tls.NewListener(ln, cfg)
	}
	c := &relpCollector{ln: ln, msgs: make(chan string, 100), cmds: make(chan string, 100)}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			nc, err := ln.Accept()
			if err != nil {
				return
			}
			go c.serve(nc)
		}
	}()
	return c
}

func (c *relpCollector) port() int { return c.ln.Addr().(*net.TCPAddr).Port }

func (c *relpCollector) serve(nc net.Conn) {
	defer nc.Close()
	br := bufio.NewReader(nc)
	for {
		r, err := readRelp(br)
		if err != nil {
			return
		}
		c.cmds <- r.command
		reply := func(data string) {
			_, _ = nc.Write(relpFrame(r.txnr, "rsp", []byte(data)))
		}
		switch r.command {
		case "open":
			reply("200 OK\nrelp_version=1\nrelp_software=mock\ncommands=syslog")
		case "syslog":
			if c.hangUp.Add(-1) >= 0 {
				return
			}
			if c.nackNext.Add(-1) >= 0 {
				reply("500 busy")
				continue
			}
			c.msgs <- string(r.data)
			reply("200 OK")
		case "close":
			reply("200 OK")
			return
		}
	}
}

func TestRELP(t *testing.T) {
	col := newRelpCollector(t, nil)
	d := Destination{Transport: RELP, Host: "127.0.0.1", Port: col.port()}
	c, err := dial(context.Background(), d)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.send([][]byte{[]byte("<110>1 one"), []byte("<110>1 two")}); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"<110>1 one", "<110>1 two"} {
		if got := <-col.msgs; got != want {
			t.Errorf("received %q, want %q", got, want)
		}
	}
	// A refusal is retried, and the retry is delivered once.
	col.nackNext.Store(2)
	if err := c.send([][]byte{[]byte("<110>1 retried")}); err != nil {
		t.Fatal(err)
	}
	if got := <-col.msgs; got != "<110>1 retried" {
		t.Errorf("received %q", got)
	}
	// A collector that keeps refusing is an error.
	col.nackNext.Store(100)
	if err := c.send([][]byte{[]byte("x")}); err == nil || !strings.Contains(err.Error(), "refused the message") {
		t.Errorf("persistent NACK: %v", err)
	}
	col.nackNext.Store(0)
	if !c.alive() {
		t.Error("connection reported closed")
	}
	c.close()
	var cmds []string
	for {
		cmd := <-col.cmds
		cmds = append(cmds, cmd)
		if cmd == "close" {
			break
		}
	}
	if got := strings.Join(cmds[:2], ","); got != "open,syslog" || cmds[len(cmds)-1] != "close" {
		t.Errorf("commands %v", cmds)
	}
}

func TestRELPS(t *testing.T) {
	pki := newPKI(t)
	col := newRelpCollector(t, pki.serverTLS(t, false))
	d := Destination{Transport: RELPS, Host: "127.0.0.1", Port: col.port(), CACert: pki.caPEM}
	c, err := dial(context.Background(), d)
	if err != nil {
		t.Fatal(err)
	}
	defer c.close()
	if err := c.send([][]byte{[]byte("<110>1 over relps")}); err != nil {
		t.Fatal(err)
	}
	if got := <-col.msgs; got != "<110>1 over relps" {
		t.Errorf("received %q", got)
	}
	d.CACert = ""
	_, err = dial(context.Background(), d)
	if msg := describe(d, err); !strings.Contains(msg, "not signed by a trusted certificate authority") {
		t.Errorf("unknown authority: %v (%s)", err, msg)
	}
}

func TestRELPRefusedOpen(t *testing.T) {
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
		defer nc.Close()
		r, _ := readRelp(bufio.NewReader(nc))
		_, _ = nc.Write(relpFrame(r.txnr, "rsp", []byte("500 no")))
	}()
	d := Destination{Transport: RELP, Host: "127.0.0.1", Port: ln.Addr().(*net.TCPAddr).Port}
	if _, err := dial(context.Background(), d); err == nil || !strings.Contains(err.Error(), "refused the RELP session") {
		t.Errorf("refused open: %v", err)
	}
}

// A collector's answers to an open: an earlier transaction's reply is skipped, a serverclose ends the
// session, a collector without the syslog command is refused, and a dropped connection is an error.
func TestRelpSessionOpenAnswers(t *testing.T) {
	run := func(t *testing.T, reply func(nc net.Conn)) error {
		t.Helper()
		a, b := net.Pipe()
		defer a.Close()
		defer b.Close()
		go func() {
			_, _ = readRelp(bufio.NewReader(b))
			reply(b)
		}()
		s := &relpSession{nc: a, br: bufio.NewReader(a)}
		return s.open()
	}
	t.Run("skips a late reply", func(t *testing.T) {
		err := run(t, func(nc net.Conn) {
			_, _ = nc.Write(relpFrame(99, "rsp", []byte("200 OK")))
			_, _ = nc.Write(relpFrame(1, "rsp", []byte("200 OK\ncommands=syslog")))
		})
		if err != nil {
			t.Errorf("%v", err)
		}
	})
	t.Run("serverclose", func(t *testing.T) {
		err := run(t, func(nc net.Conn) { _, _ = nc.Write(relpFrame(0, "serverclose", nil)) })
		if err == nil || !strings.Contains(err.Error(), "closed the RELP session") {
			t.Errorf("%v", err)
		}
	})
	t.Run("no syslog command", func(t *testing.T) {
		err := run(t, func(nc net.Conn) { _, _ = nc.Write(relpFrame(1, "rsp", []byte("200 OK\ncommands=other"))) })
		if err == nil || !strings.Contains(err.Error(), "does not offer the syslog command") {
			t.Errorf("%v", err)
		}
	})
	t.Run("dropped connection", func(t *testing.T) {
		if err := run(t, func(nc net.Conn) { _ = nc.Close() }); err == nil {
			t.Error("no error")
		}
	})
}
