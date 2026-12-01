package jobs

import (
	"fmt"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// capture keeps the first and last part of a stream (ADR-0017): a script
// that prints megabytes still reports how it started and how it ended.
type capture struct {
	mu       sync.Mutex
	headSize int
	tailSize int
	head     []byte
	ring     []byte
	pos      int
	full     bool
	total    int64
	// limit is the longest text Text returns.
	limit int
}

func newCapture() *capture {
	return &capture{headSize: agentproto.StreamHead, tailSize: agentproto.StreamTail, limit: agentproto.MaxLegacyStreamBytes}
}

// newFullCapture keeps what a server of protocol level 4 stores: up to
// 3 MiB of a stream (ADR-0064, "Full output").
func newFullCapture() *capture {
	return &capture{headSize: agentproto.FullStreamHead, tailSize: agentproto.FullStreamTail, limit: agentproto.MaxStreamBytes}
}

// Write never fails, so a chatty script is never blocked or killed by its
// output.
func (c *capture) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	n := len(p)
	c.total += int64(n)
	if room := c.headSize - len(c.head); room > 0 {
		k := min(room, len(p))
		c.head = append(c.head, p[:k]...)
		p = p[k:]
	}
	if len(p) == 0 {
		return n, nil
	}
	if c.ring == nil {
		c.ring = make([]byte, c.tailSize)
	}
	if len(p) >= c.tailSize {
		copy(c.ring, p[len(p)-c.tailSize:])
		c.pos, c.full = 0, true
		return n, nil
	}
	for len(p) > 0 {
		k := copy(c.ring[c.pos:], p)
		c.pos += k
		p = p[k:]
		if c.pos == c.tailSize {
			c.pos, c.full = 0, true
		}
	}
	return n, nil
}

// Text returns the kept output as UTF-8 without NUL, with a marker where
// bytes were dropped, and whether any were. Output in Windows' console code
// page is converted.
func (c *capture) Text() (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	var tail []byte
	if c.full {
		tail = append(append([]byte{}, c.ring[c.pos:]...), c.ring[:c.pos]...)
	} else if c.ring != nil {
		tail = c.ring[:c.pos]
	}
	omitted := c.total - int64(len(c.head)) - int64(len(tail))
	if omitted <= 0 {
		return clean(decodeOutput(append(append([]byte{}, c.head...), tail...)), c.limit), false
	}
	head := c.head
	// Do not split a character at either cut.
	for i := 0; i < utf8.UTFMax && len(head) > 0; i++ {
		if r, size := utf8.DecodeLastRune(head); r != utf8.RuneError || size != 1 {
			break
		}
		head = head[:len(head)-1]
	}
	for i := 0; i < utf8.UTFMax-1 && len(tail) > 0 && !utf8.RuneStart(tail[0]); i++ {
		tail = tail[1:]
	}
	marker := fmt.Sprintf("\n\n[… %d bytes omitted …]\n\n", omitted)
	return clean(decodeOutput(head)+marker+decodeOutput(tail), c.limit), true
}

// clean makes output storable: valid UTF-8, no NUL, at most
// limit bytes.
func clean(s string, limit int) string {
	s = strings.ReplaceAll(strings.ToValidUTF8(s, "�"), "\x00", "")
	if len(s) <= limit {
		return s
	}
	cut := limit
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

// fitStreams cuts the middle out of the longer output stream until the
// request is within agentproto.MaxResultBody, as JSON-escaping can make
// text several times as long as it is (control characters take six bytes).
// A stream it cut is marked truncated.
func fitStreams(res *agentproto.ResultRequest) {
	for requestSize(*res) > agentproto.MaxResultBody {
		s, cut := &res.Stdout, &res.StdoutTruncated
		if len(res.Stderr) > len(res.Stdout) {
			s, cut = &res.Stderr, &res.StderrTruncated
		}
		if len(*s) < 1024 {
			return
		}
		*s, *cut = shrinkStream(*s), true
	}
}

// shrinkStream keeps the first and last three eighths of s, with a marker
// for the bytes between, and does not split a character at either cut.
func shrinkStream(s string) string {
	keep := len(s) * 3 / 8
	head, tail := s[:keep], s[len(s)-keep:]
	for len(head) > 0 && !utf8.ValidString(head) {
		head = head[:len(head)-1]
	}
	for len(tail) > 0 && !utf8.RuneStart(tail[0]) {
		tail = tail[1:]
	}
	return head + fmt.Sprintf("\n\n[… %d bytes omitted …]\n\n", len(s)-len(head)-len(tail)) + tail
}
