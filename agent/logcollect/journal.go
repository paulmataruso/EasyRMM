package logcollect

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Sources of the Linux reader.
const (
	SourceSystem = "linux.system"
	SourceAuth   = "linux.auth"
	SourceAudit  = "linux.audit"
	SourceAV     = "linux.av"
)

// Journal reads systemd's journal through journalctl, which the collector
// runs as its own user with the journal's group (ADR-0060): journalctl finds
// and opens the journal's files itself, which descriptors could not do. It
// starts no other process and passes no user input to it.
type Journal struct {
	// Match limits the read to one unit or syslog identifier, for a custom
	// source (ADR-0060): the events then carry Custom as their source.
	Match  Match
	Custom string
	// Suffix tells apart the readers of one source that read several units.
	Suffix string
	// Command is the journalctl binary; default "journalctl".
	Command string
	// Run starts it, replaced by tests: it returns the output and a function
	// that stops the process.
	Run func(ctx context.Context, name string, args ...string) (io.ReadCloser, func() error, error)
}

// Match selects journal entries by unit or syslog identifier. The values are
// checked against agentproto.ParseLogSources' patterns before they get here
// and are passed as one argument each, never through a shell.
type Match struct{ Unit, Identifier string }

// Name implements Reader.
func (j *Journal) Name() string {
	if j.Custom != "" {
		if j.Suffix != "" {
			return "journal:" + j.Custom + ":" + j.Suffix
		}
		return "journal:" + j.Custom
	}
	return "journal"
}

// Read implements Reader. The cursor is journald's own.
func (j *Journal) Read(ctx context.Context, cursor string, since time.Time, limit int) ([]logblock.Event, string, error) {
	cmd := j.Command
	if cmd == "" {
		cmd = "journalctl"
	}
	args := []string{"--output=json", "--no-pager", "--quiet"}
	if j.Match.Unit != "" {
		args = append(args, "--unit="+j.Match.Unit)
	}
	if j.Match.Identifier != "" {
		args = append(args, "--identifier="+j.Match.Identifier)
	}
	if cursor != "" {
		args = append(args, "--after-cursor="+cursor)
	} else {
		args = append(args, "--since=@"+strconv.FormatInt(since.Unix(), 10))
	}
	parent := ctx
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	run := j.Run
	if run == nil {
		run = start
	}
	out, wait, err := run(ctx, cmd, args...)
	if err != nil {
		return nil, cursor, fmt.Errorf("starting journalctl: %w", err)
	}
	sc := bufio.NewScanner(out)
	sc.Buffer(make([]byte, 64<<10), 4<<20)
	var evs []logblock.Event
	next := cursor
	for sc.Scan() {
		e, cur, ok := ParseJournal(sc.Bytes())
		if !ok {
			continue
		}
		if j.Custom != "" {
			e.Source = j.Custom
			e.ID = e.Fields["identifier"]
		}
		evs = append(evs, e)
		next = cur
		if len(evs) >= limit {
			break
		}
	}
	scanErr := sc.Err()
	cancel() // stops journalctl when the limit ended the read early
	_ = out.Close()
	werr := wait()
	if len(evs) == 0 && scanErr == nil && werr != nil && parent.Err() == nil {
		return nil, cursor, fmt.Errorf("journalctl: %w", werr)
	}
	if scanErr != nil && len(evs) == 0 {
		return nil, cursor, scanErr
	}
	return evs, next, nil
}

func start(ctx context.Context, name string, args ...string) (io.ReadCloser, func() error, error) {
	c := exec.CommandContext(ctx, name, args...) //nolint:gosec // journalctl, with arguments built here from a cursor journald made
	out, err := c.StdoutPipe()
	if err != nil {
		return nil, nil, err
	}
	if err := c.Start(); err != nil {
		return nil, nil, err
	}
	return out, c.Wait, nil
}

// authIdentifiers are the programs whose lines are sign-in events.
var authIdentifiers = map[string]bool{
	"sshd": true, "sudo": true, "su": true, "login": true, "systemd-logind": true,
	"polkitd": true, "passwd": true, "chpasswd": true, "useradd": true, "userdel": true,
	"usermod": true, "groupadd": true, "gdm-password": true, "lightdm": true, "sddm": true,
}

// ParseJournal turns one line of `journalctl --output=json` into an event and
// the line's cursor. It reports false for a line that is not an entry.
func ParseJournal(line []byte) (logblock.Event, string, bool) {
	var raw map[string]json.RawMessage
	if json.Unmarshal(line, &raw) != nil {
		return logblock.Event{}, "", false
	}
	str := func(k string) string {
		v, ok := raw[k]
		if !ok {
			return ""
		}
		var s string
		if json.Unmarshal(v, &s) == nil {
			return s
		}
		var arr []int // a message with bytes journald does not call text
		if json.Unmarshal(v, &arr) == nil {
			return "[binary data, " + strconv.Itoa(len(arr)) + " bytes]"
		}
		return ""
	}
	cursor := str("__CURSOR")
	us, err := strconv.ParseInt(str("__REALTIME_TIMESTAMP"), 10, 64)
	if cursor == "" || err != nil {
		return logblock.Event{}, "", false
	}
	e := logblock.Event{
		Time:    time.UnixMicro(us).UTC(),
		Source:  SourceSystem,
		Message: str("MESSAGE"),
		Level:   journalLevel(str("PRIORITY")),
		Fields:  map[string]string{},
	}
	if e.Level == "info" {
		if l := logfmtLevel(e.Message); l != "" {
			e.Level = l
		}
	}
	for field, key := range map[string]string{
		"_SYSTEMD_UNIT": "unit", "SYSLOG_IDENTIFIER": "identifier", "_PID": "pid",
		"_UID": "uid", "_COMM": "comm", "_HOSTNAME": "host", "_TRANSPORT": "transport",
	} {
		if v := str(field); v != "" {
			e.Fields[key] = v
		}
	}
	switch id := e.Fields["identifier"]; {
	case authIdentifiers[id] || str("SYSLOG_FACILITY") == "4" || str("SYSLOG_FACILITY") == "10":
		e.Source = SourceAuth
		e.ID = id
	case avUnit(e.Fields["unit"]):
		e.Source = SourceAV
		e.ID = id
	}
	return e, cursor, true
}

// avUnit says whether a systemd unit is an antivirus one: Defender for
// Endpoint's or ClamAV's.
func avUnit(u string) bool {
	switch u {
	case "mdatp.service", "clamav-daemon.service", "clamav-freshclam.service":
		return true
	}
	return strings.HasPrefix(u, "clamd@") && strings.HasSuffix(u, ".service")
}

// logfmtLevel reads the level a program wrote into its own line (dockerd and
// containerd write `level=error msg=...` at journal priority 6): "" when the
// message has none.
func logfmtLevel(msg string) string {
	i := strings.Index(msg, "level=")
	if i < 0 || (i > 0 && msg[i-1] != ' ') {
		return ""
	}
	v := msg[i+len("level="):]
	if j := strings.IndexAny(v, " \t"); j >= 0 {
		v = v[:j]
	}
	switch strings.ToLower(strings.Trim(v, `"`)) {
	case "fatal", "panic", "error", "err", "critical":
		return "error"
	case "warn", "warning":
		return "warn"
	}
	return ""
}

func journalLevel(p string) string {
	switch p {
	case "0", "1", "2", "3":
		return "error"
	case "4":
		return "warn"
	case "7":
		return "debug"
	}
	return "info"
}
