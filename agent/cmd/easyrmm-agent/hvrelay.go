package main

import (
	"context"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/hvrelay"
	"github.com/paulmataruso/easyrmm/agent/hvssh"
	"github.com/paulmataruso/easyrmm/agent/jobs"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// wsStream adapts the relay stream's WebSocket to hvrelay.Stream: binary messages are the target's bytes, text messages are
// control frames.
type wsStream struct {
	c    *websocket.Conn
	once sync.Once
}

func (s *wsStream) Read(ctx context.Context) (bool, []byte, error) {
	typ, p, err := s.c.Read(ctx)
	return typ == websocket.MessageText, p, err
}

func (s *wsStream) Write(ctx context.Context, text bool, p []byte) error {
	typ := websocket.MessageBinary
	if text {
		typ = websocket.MessageText
	}
	return s.c.Write(ctx, typ, p)
}

// Close ends the stream with the close code the contract gives the reason (1000 when it is not one of its own).
func (s *wsStream) Close(reason string) {
	s.once.Do(func() {
		code := websocket.StatusNormalClosure
		if r, ok := hvaccess.CloseReasonFor(reason); ok {
			code = websocket.StatusCode(r.WS) //nolint:gosec // the contract's table
		}
		_ = s.c.Close(code, reason)
	})
}

// serverAddrs are the addresses of the server the agent talks to, for the relay's denial list. A name is looked up here, in
// the agent's own code, and never inside the relay package; the answer is kept for a minute.
func serverAddrs(host string) func() []netip.Addr {
	var mu sync.Mutex
	var cached []netip.Addr
	var at time.Time
	return func() []netip.Addr {
		mu.Lock()
		defer mu.Unlock()
		if time.Since(at) < time.Minute {
			return cached
		}
		var out []netip.Addr
		if a, err := netip.ParseAddr(host); err == nil {
			out = []netip.Addr{a}
		} else {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if addrs, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host); err == nil {
				out = addrs
			}
		}
		cached, at = out, time.Now()
		return cached
	}
}

// deviceRelays is the Hyper-V relay manager once it exists: the wallpaper asks it which Remote Desktop sessions are its own.
var deviceRelays atomic.Pointer[hvrelay.Manager]

// brokeredRDP are the local endpoints of the agent's own relay connections to the Remote Desktop listener; none before the relay exists.
func brokeredRDP() []netip.AddrPort {
	if m := deviceRelays.Load(); m != nil {
		return m.DeviceRDPEndpoints()
	}
	return nil
}

// hvRelayNatives are the Hyper-V relay's and the SSH install's native actions (ADR-0104): on a Windows computer only; the relays end with ctx.
func hvRelayNatives(ctx context.Context, c *client.Client, e *env) map[string]jobs.NativeHandler {
	m := hvrelay.NewManager(ctx, hvrelay.Config{
		Host: hvrelay.NewWindowsHost(),
		Dial: func(ctx context.Context, sessionID string, token []byte) (hvrelay.Stream, error) {
			ws, err := c.HVRelayStream(ctx, sessionID, token)
			if err != nil {
				return nil, err
			}
			return &wsStream{c: ws}, nil
		},
		DenyAddrs: serverAddrs(c.ServerHost()),
		Log:       e.log,
		Accounts:  hvrelay.NewWindowsAccounts(),
		RDP:       hvrelay.NewWindowsRDP(),
		// A console may ask for the host's enhanced session (the VM ID followed by the contract's one suffix); the server asks only when the host setting is on.
		EnhancedBuilt: true,
	})
	deviceRelays.Store(m)
	// The dead-man of the temporary console accounts: every one left by an earlier run goes now, expired ones go later.
	m.RunSweeper()
	natives := map[string]jobs.NativeHandler{
		hvrelay.NativeOpen:     m.OpenHandler(),
		hvrelay.NativeClose:    m.CloseHandler(),
		hvrelay.NativeRDPOpen:  m.OpenRDPHandler(),
		hvrelay.NativeRDPClose: m.CloseRDPHandler(),
	}
	// The one-click install into a Linux virtual machine over SSH (ADR-0104, plan section 7.3): the same address proof, the same dial.
	ssh := hvssh.NewManager(hvssh.Config{Host: hvrelay.NewWindowsHost(), DenyAddrs: serverAddrs(c.ServerHost()), Log: e.log})
	for name, h := range ssh.Handlers() {
		natives[name] = h
	}
	return natives
}
