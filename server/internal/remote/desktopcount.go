package remote

import (
	"net"
	"sync"
)

// The gateway sees an agent's desktop relay open and close, which is when a
// technician's remote desktop session starts and ends on the device. It
// counts them per device (by MeshCentral node ID) and says when the count
// changes, so that the server can tell the agent to show the session
// wallpaper (ADR-0107). Terminal and file relays are not counted.

// DesktopSessions is how many remote desktop sessions are open on a device.
func (g *Gateway) DesktopSessions(node string) int {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.desktops[node]
}

// OnDesktopChange has f called with the device's node ID each time its count
// of desktop sessions changes. f must return quickly.
func (g *Gateway) OnDesktopChange(f func(node string)) {
	g.mu.Lock()
	g.onDesktop = f
	g.mu.Unlock()
}

// countDesktop counts one more desktop relay of a device and returns c
// wrapped so that the count falls when c is closed, once.
func (g *Gateway) countDesktop(node string, c net.Conn) net.Conn {
	g.mu.Lock()
	if g.desktops == nil {
		g.desktops = map[string]int{}
	}
	g.desktops[node]++
	f := g.onDesktop
	g.mu.Unlock()
	if f != nil {
		f(node)
	}
	return &countedConn{Conn: c, release: func() {
		g.mu.Lock()
		if g.desktops[node]--; g.desktops[node] <= 0 {
			delete(g.desktops, node)
		}
		f := g.onDesktop
		g.mu.Unlock()
		if f != nil {
			f(node)
		}
	}}
}

// countedConn runs release once when the connection is closed.
type countedConn struct {
	net.Conn
	once    sync.Once
	release func()
}

func (c *countedConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(c.release)
	return err
}
