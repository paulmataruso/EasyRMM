// Command logreceiver is the bundle test's receiver for forwarded logs
// (ADR-0060, Forwarding; ADR-0053): a syslog receiver over TLS (RFC 5425, octet
// counting) and a webhook receiver. Each records what arrives, one line per
// message, in a file the test reads, and answers the way a real one does. It is
// a test tool: it keeps nothing but that file and never leaves the run.
//
//	logreceiver syslog  --listen 127.0.0.1:16514 --cert c.pem --key k.pem --out syslog.log
//	logreceiver webhook --listen 127.0.0.1:16580 --out webhook.log
//
// The webhook receiver answers 200 to every POST and records the time (to the
// millisecond) and the first 200 bytes of the body, so a burst can be counted
// and its pace read.
package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

// maxFrame bounds one syslog message: a receiver that takes any length is a
// receiver that can be made to hold a gigabyte.
const maxFrame = 64 << 10

// record appends one line to the output file, safely for many connections.
type record struct {
	mu sync.Mutex
	w  io.Writer
}

func (r *record) line(format string, args ...any) {
	r.mu.Lock()
	defer r.mu.Unlock()
	_, _ = fmt.Fprintf(r.w, format+"\n", args...)
}

// readFrames reads octet-counted messages ("123 <message>") until the
// connection ends, and calls got with each. A frame whose length is not a
// number, or is too large, ends the connection.
func readFrames(c io.Reader, got func(msg string)) error {
	br := bufio.NewReader(c)
	for {
		var n int
		var digits strings.Builder
		for {
			b, err := br.ReadByte()
			if err != nil {
				if errors.Is(err, io.EOF) && digits.Len() == 0 {
					return nil
				}
				return err
			}
			if b == ' ' {
				break
			}
			if b < '0' || b > '9' || digits.Len() > 6 {
				return errors.New("a frame does not start with its length")
			}
			digits.WriteByte(b)
		}
		n, err := strconv.Atoi(digits.String())
		if err != nil || n <= 0 || n > maxFrame {
			return errors.New("a frame's length is not valid")
		}
		msg := make([]byte, n)
		if _, err := io.ReadFull(br, msg); err != nil {
			return err
		}
		got(string(msg))
	}
}

func serveSyslog(l net.Listener, rec *record) {
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		go func() {
			defer func() { _ = c.Close() }()
			_ = c.SetDeadline(time.Now().Add(10 * time.Minute))
			if err := readFrames(c, func(m string) { rec.line("%s", strings.ReplaceAll(m, "\n", " ")) }); err != nil {
				rec.line("# connection ended: %v", err)
			}
		}()
	}
}

// webhookHandler records each POST and answers 200.
func webhookHandler(rec *record) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 200))
		_, _ = io.Copy(io.Discard, r.Body)
		rec.line("%s %s", time.Now().UTC().Format("2006-01-02T15:04:05.000Z"), strings.ReplaceAll(string(body), "\n", " "))
		w.WriteHeader(http.StatusOK)
	})
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: logreceiver syslog|webhook --listen ADDR --out FILE [--cert FILE --key FILE]")
		os.Exit(2)
	}
	mode := os.Args[1]
	fs := flag.NewFlagSet(mode, flag.ExitOnError)
	listen := fs.String("listen", "127.0.0.1:16514", "address to listen on")
	out := fs.String("out", "", "file to record to")
	cert := fs.String("cert", "", "certificate (syslog)")
	key := fs.String("key", "", "private key (syslog)")
	_ = fs.Parse(os.Args[2:])
	if *out == "" {
		fmt.Fprintln(os.Stderr, "--out is required")
		os.Exit(2)
	}
	f, err := os.OpenFile(*out, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600) //nolint:gosec // the test's own file
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	rec := &record{w: f}
	l, err := (&net.ListenConfig{}).Listen(context.Background(), "tcp", *listen)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	switch mode {
	case "syslog":
		pair, err := tls.LoadX509KeyPair(*cert, *key)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		serveSyslog(tls.NewListener(l, &tls.Config{Certificates: []tls.Certificate{pair}, MinVersion: tls.VersionTLS12}), rec)
	case "webhook":
		srv := &http.Server{Handler: webhookHandler(rec), ReadHeaderTimeout: 10 * time.Second}
		_ = srv.Serve(l)
	default:
		fmt.Fprintln(os.Stderr, "the mode is syslog or webhook")
		os.Exit(2)
	}
}
