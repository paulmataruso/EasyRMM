package rdgw

import (
	"bufio"
	"encoding/binary"
	"net"
	"net/http"
	"sync"

	"github.com/coder/websocket"
)

// The WebSocket library does not say which close status a client sent: its net.Conn turns 1000 and 1001 into a bare io.EOF and
// keeps the frame to itself. closeTap follows the frame boundaries of the bytes read from the client, under the library, and
// keeps the close frame's status and reason for the tunnel's log line. It changes nothing that passes through it.

// closeTap parses the client's frames (RFC 6455 5.2). Only one goroutine reads at a time; mu guards what others look at.
type closeTap struct {
	head    []byte // the header of the frame being read, as far as it has come
	left    uint64 // payload bytes still to come
	isClose bool
	mask    [4]byte
	payload []byte // a close frame's payload so far, at most 125 bytes (5.5)

	mu  sync.Mutex
	got *websocket.CloseError
}

// frame is the close frame the client sent, if one arrived.
func (c *closeTap) frame() (websocket.CloseError, bool) {
	if c == nil {
		return websocket.CloseError{}, false // a connection with no WebSocket under it (the fuzzer's)
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.got == nil {
		return websocket.CloseError{}, false
	}
	return *c.got, true
}

// see takes the next bytes read from the client.
func (c *closeTap) see(b []byte) {
	for len(b) > 0 {
		if c.left == 0 {
			c.head = append(c.head, b[0])
			b = b[1:]
			c.header()
			continue
		}
		n := int(min(c.left, uint64(len(b)))) //nolint:gosec // at most len(b)
		if c.isClose {
			c.payload = append(c.payload, b[:n]...)
		}
		b = b[n:]
		if c.left -= uint64(n); c.left == 0 {
			c.done()
		}
	}
}

// header reads the header once it is whole.
func (c *closeTap) header() {
	if len(c.head) < 2 {
		return
	}
	n := uint64(c.head[1] & 0x7f)
	ext := 0
	switch n {
	case 126:
		ext = 2
	case 127:
		ext = 8
	}
	key := 0
	if c.head[1]&0x80 != 0 {
		key = 4
	}
	if len(c.head) < 2+ext+key {
		return
	}
	switch ext {
	case 2:
		n = uint64(binary.BigEndian.Uint16(c.head[2:]))
	case 8:
		n = binary.BigEndian.Uint64(c.head[2:])
	}
	c.mask = [4]byte{}
	copy(c.mask[:], c.head[2+ext:])
	c.isClose = c.head[0]&0x0f == 0x8 && n <= 125
	c.payload = c.payload[:0]
	c.left = n
	c.head = c.head[:0]
	if n == 0 {
		c.done()
	}
}

// done ends a frame.
func (c *closeTap) done() {
	if !c.isClose {
		return
	}
	c.isClose = false
	for i := range c.payload {
		c.payload[i] ^= c.mask[i%4]
	}
	ce := websocket.CloseError{Code: websocket.StatusNoStatusRcvd}
	if len(c.payload) >= 2 {
		ce.Code = websocket.StatusCode(binary.BigEndian.Uint16(c.payload))
		ce.Reason = string(c.payload[2:])
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.got == nil {
		c.got = &ce
	}
}

// tappedWriter hands the upgrade a connection whose reads the tap sees.
type tappedWriter struct {
	http.ResponseWriter
	tap *closeTap
}

// Unwrap lets http.ResponseController reach what the writer underneath can do.
func (w tappedWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

// Hijack implements http.Hijacker. The server's buffered bytes are seen here, since the library reads them from the buffer and
// not from the connection.
func (w tappedWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	nc, brw, err := http.NewResponseController(w.ResponseWriter).Hijack()
	if err != nil {
		return nil, nil, err
	}
	if n := brw.Reader.Buffered(); n > 0 {
		early, _ := brw.Peek(n)
		w.tap.see(early)
	}
	return tappedConn{nc, w.tap}, brw, nil
}

type tappedConn struct {
	net.Conn
	tap *closeTap
}

func (c tappedConn) Read(p []byte) (int, error) {
	n, err := c.Conn.Read(p)
	c.tap.see(p[:n])
	return n, err
}
