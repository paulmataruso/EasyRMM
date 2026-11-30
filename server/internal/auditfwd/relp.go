package auditfwd

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"time"
)

// RELP (Reliable Event Logging Protocol, as spoken by rsyslog's imrelp)
// carries syslog over TCP or TLS with an acknowledgement for each message.
// Every frame is
//
//	TXNR SP COMMAND SP DATALEN SP DATA LF
//
// and the collector answers each one with a "rsp" frame whose data starts
// with a status line, "200 OK" when the command was accepted.

const (
	relpOffers = "relp_version=1\nrelp_software=easyrmm\ncommands=syslog"
	// relpAttempts is how many times one message is offered before the
	// collector's refusal is reported.
	relpAttempts = 3
	// maxRelpResponse bounds a collector's reply data.
	maxRelpResponse = 4 << 10
)

// relpSession is the RELP state of one connection.
type relpSession struct {
	nc   net.Conn
	br   *bufio.Reader
	txnr int
}

// relpFrame encodes one RELP command.
func relpFrame(txnr int, command string, data []byte) []byte {
	out := strconv.AppendInt(nil, int64(txnr), 10)
	out = append(out, ' ')
	out = append(out, command...)
	out = append(out, ' ')
	out = strconv.AppendInt(out, int64(len(data)), 10)
	if len(data) > 0 {
		out = append(out, ' ')
		out = append(out, data...)
	}
	return append(out, '\n')
}

// relpResponse is a parsed frame from the collector.
type relpResponse struct {
	txnr    int
	command string
	data    []byte
}

// ok reports whether the reply is a "rsp" with status 200.
func (r relpResponse) ok() bool {
	if r.command != "rsp" {
		return false
	}
	status, _, _ := strings.Cut(r.status(), " ")
	return status == "200"
}

// status is the first line of the reply data, such as "200 OK".
func (r relpResponse) status() string {
	line, _, _ := strings.Cut(string(r.data), "\n")
	return strings.TrimSpace(line)
}

// readRelp parses one frame.
func readRelp(br *bufio.Reader) (relpResponse, error) {
	var r relpResponse
	field := func(delim byte) (string, error) {
		s, err := br.ReadString(delim)
		if err != nil {
			return "", err
		}
		return s[:len(s)-1], nil
	}
	s, err := field(' ')
	if err != nil {
		return r, err
	}
	if r.txnr, err = strconv.Atoi(s); err != nil {
		return r, fmt.Errorf("RELP: bad transaction number %q", s)
	}
	if r.command, err = field(' '); err != nil {
		return r, err
	}
	// The length ends at a space when data follows, at LF when none does.
	var lenStr strings.Builder
	var sep byte
	for {
		b, err := br.ReadByte()
		if err != nil {
			return r, err
		}
		if b == ' ' || b == '\n' {
			sep = b
			break
		}
		if lenStr.Len() > 9 {
			return r, errors.New("RELP: bad data length")
		}
		lenStr.WriteByte(b)
	}
	n, err := strconv.Atoi(lenStr.String())
	if err != nil || n < 0 || n > maxRelpResponse {
		return r, fmt.Errorf("RELP: bad data length %q", lenStr.String())
	}
	if sep == ' ' {
		r.data = make([]byte, n)
		if _, err := io.ReadFull(br, r.data); err != nil {
			return r, err
		}
		if b, err := br.ReadByte(); err != nil {
			return r, err
		} else if b != '\n' {
			return r, errors.New("RELP: frame does not end with a line feed")
		}
	} else if n != 0 {
		return r, errors.New("RELP: frame is shorter than its length")
	}
	return r, nil
}

// exchange sends one command and returns the reply carrying its
// transaction number.
func (s *relpSession) exchange(command string, data []byte) (relpResponse, error) {
	s.txnr++
	_ = s.nc.SetDeadline(time.Now().Add(writeTimeout))
	if _, err := s.nc.Write(relpFrame(s.txnr, command, data)); err != nil {
		return relpResponse{}, err
	}
	for {
		resp, err := readRelp(s.br)
		if err != nil {
			return resp, err
		}
		if resp.command == "serverclose" {
			return resp, errors.New("the collector closed the RELP session")
		}
		if resp.txnr == s.txnr {
			return resp, nil
		}
		// A reply to an earlier transaction: skip it.
	}
}

// open starts the session.
func (s *relpSession) open() error {
	resp, err := s.exchange("open", []byte(relpOffers))
	if err != nil {
		return err
	}
	if !resp.ok() {
		return fmt.Errorf("the collector refused the RELP session: %s", resp.status())
	}
	if !strings.Contains(string(resp.data), "syslog") {
		return errors.New("the collector's RELP does not offer the syslog command")
	}
	return nil
}

// send delivers each message and waits for its acknowledgement, offering it
// again after a refusal.
func (s *relpSession) send(msgs [][]byte) error {
	for _, m := range msgs {
		var last string
		for attempt := 0; ; attempt++ {
			if attempt == relpAttempts {
				return fmt.Errorf("the collector refused the message %d times: %s", relpAttempts, last)
			}
			resp, err := s.exchange("syslog", m)
			if err != nil {
				return err
			}
			if resp.ok() {
				break
			}
			last = resp.status()
		}
	}
	return nil
}

// close ends the session; the collector's reply is not waited for.
func (s *relpSession) close() {
	s.txnr++
	_ = s.nc.SetWriteDeadline(time.Now().Add(time.Second))
	_, _ = s.nc.Write(relpFrame(s.txnr, "close", nil))
}
