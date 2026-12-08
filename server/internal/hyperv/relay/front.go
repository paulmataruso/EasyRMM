package relay

import (
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// Conn is the pipe between the relay and the client side of a session: what the client sends is read, what the target sends is
// written. For the browser front it is guacd's RDP connection; for the native front it is one end of a pipe whose other end is
// the gateway's tunnel. The write deadline is how the relay catches a client that stops reading.
type Conn interface {
	io.ReadWriteCloser
	SetWriteDeadline(time.Time) error
}

// Front is the client side of a relay session (ADR-0107). One interface replaces the guacd-specific raw connection and its
// ready channel, so a session can be fronted by guacd (the browser) or by the gateway (the Remote Desktop app).
type Front interface {
	// Ready is closed when the client side is attached (guacd's raw connection, or the gateway's Conn).
	Ready() <-chan struct{}
	// Conn is valid after Ready.
	Conn() Conn
	// Kind is hvaccess.FrontBrowser or hvaccess.FrontNative; the lifecycle rules key on it.
	Kind() string
}

// guacdFront is the browser's front: guacd's RDP connection to the one-shot listener, once it has arrived.
type guacdFront struct {
	ready chan struct{}
	once  sync.Once
	mu    sync.Mutex
	c     net.Conn
}

func newGuacdFront() *guacdFront { return &guacdFront{ready: make(chan struct{})} }

func (f *guacdFront) Ready() <-chan struct{} { return f.ready }
func (f *guacdFront) Kind() string           { return hvaccess.FrontBrowser }

func (f *guacdFront) Conn() Conn {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.c == nil {
		return nil
	}
	return f.c
}

// attach joins guacd's connection; it does nothing twice.
func (f *guacdFront) attach(c net.Conn) {
	f.once.Do(func() {
		f.mu.Lock()
		f.c = c
		f.mu.Unlock()
		close(f.ready)
	})
}

// pipeFront is the native front: a synchronous in-memory pipe. The relay holds one end (Conn); the gateway gets the other,
// the client side, from Attach.
type pipeFront struct {
	ready  chan struct{}
	relay  net.Conn
	client net.Conn
}

// newPipeFront makes the native front. It is ready at once: the gateway reads the client end only after Attach returns, and a
// synchronous pipe holds the agent's first bytes until then.
func newPipeFront() *pipeFront {
	r, c := net.Pipe()
	f := &pipeFront{ready: make(chan struct{}), relay: r, client: c}
	close(f.ready)
	return f
}

func (f *pipeFront) Ready() <-chan struct{} { return f.ready }
func (f *pipeFront) Kind() string           { return hvaccess.FrontNative }
func (f *pipeFront) Conn() Conn             { return f.relay }

// clientConn is the end the gateway reads the target's bytes from and writes the client's bytes to.
func (f *pipeFront) clientConn() Conn { return f.client }

// tunable is a duration a test may change while a session's goroutines still read it: the reads and the writes are atomic.
type tunable struct{ ns atomic.Int64 }

func newTunable(d time.Duration) *tunable {
	t := &tunable{}
	t.ns.Store(int64(d))
	return t
}

func (t *tunable) get() time.Duration  { return time.Duration(t.ns.Load()) }
func (t *tunable) set(d time.Duration) { t.ns.Store(int64(d)) }
