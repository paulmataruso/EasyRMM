// Command fwd is the S-A11 / S-A5 spike helper: a tiny TCP forwarder that runs as SYSTEM on the
// test Hyper-V host. It stands in for the product's relay agent so that guacd's CredSSP session
// reaches VMMS (127.0.0.1:2179) or a guest (10.77.0.11:3389) from a SYSTEM process, which is the
// path the product will take. The product's agent dials OUT; this stand-in listens, because the
// spike needs no server. It copies bytes and logs addresses and counts only.
//
// It exits on its own after -ttl, so a forgotten forwarder cannot outlive the proof window.
package main

import (
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	listen := flag.String("listen", "", "address to listen on")
	target := flag.String("target", "", "address to forward to")
	allow := flag.String("allow", "", "only accept this source IP")
	ttl := flag.Duration("ttl", 30*time.Minute, "exit after this long")
	logPath := flag.String("log", "", "log file")
	flag.Parse()
	if *listen == "" || *target == "" || *allow == "" {
		fmt.Fprintln(os.Stderr, "usage: fwd -listen a -target b -allow ip [-ttl d] [-log f]")
		os.Exit(2)
	}
	var lf io.Writer = os.Stdout
	if *logPath != "" {
		f, err := os.OpenFile(*logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		defer f.Close()
		lf = f
	}
	logf := func(format string, a ...any) {
		fmt.Fprintf(lf, "%s %s\n", time.Now().UTC().Format("15:04:05.000"), fmt.Sprintf(format, a...))
	}
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		logf("listen: %v", err)
		os.Exit(1)
	}
	logf("listening %s -> %s, only from %s, ttl %s", *listen, *target, *allow, *ttl)
	go func() {
		time.Sleep(*ttl)
		logf("ttl reached, exiting")
		ln.Close()
		os.Exit(0)
	}()
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		src, _, _ := net.SplitHostPort(c.RemoteAddr().String())
		if src != *allow {
			logf("refused %s", src)
			c.Close()
			continue
		}
		go func(c net.Conn) {
			defer c.Close()
			t, err := net.DialTimeout("tcp", *target, 5*time.Second)
			if err != nil {
				logf("dial %s: %v", *target, err)
				return
			}
			defer t.Close()
			logf("open %s -> %s (target sees local %s)", c.RemoteAddr(), *target, t.LocalAddr())
			var up, down atomic.Int64
			var wg sync.WaitGroup
			wg.Add(2)
			go func() { defer wg.Done(); n, _ := io.Copy(t, c); up.Store(n); t.(*net.TCPConn).CloseWrite() }()
			go func() { defer wg.Done(); n, _ := io.Copy(c, t); down.Store(n); c.(*net.TCPConn).CloseWrite() }()
			wg.Wait()
			logf("close %s up=%d down=%d", c.RemoteAddr(), up.Load(), down.Load())
		}(c)
	}
}
