package logcollect

import (
	"bytes"
	"context"
	"fmt"
	"hash/fnv"
	"io"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Audit reads auditd's log through descriptors the agent opened and passed
// (the log is readable by root only, and the collector has no privilege); the
// application log files of the catalog are read the same way. The files come
// oldest first, the current one last. The cursor is "<inode>:<offset>[:<print>]":
// reading continues in the file with that inode from that offset, so a rotation
// (the file renamed, its inode kept) loses nothing. The print is a hash of the
// file's first 256 bytes, once it has that many: a new file that was given the
// inode of a deleted one (the file system reuses them) has another print and
// is read from its start. A file that is smaller than the offset was truncated
// (copytruncate) and is read from its start. It reads with ReadAt, so the
// descriptors' shared offsets never matter.
type Audit struct {
	// Files returns the descriptors.
	Files func() ([]*os.File, error)
	// Close has the reader close the descriptors after each read: they are
	// fresh ones the agent passed.
	Close bool
	// Label names the reader in the cursors, and Parse reads a line: the
	// defaults are "audit" and ParseAudit. linux.file reads its files the
	// same way.
	Label string
	Parse func(line string) (logblock.Event, bool)
}

const chunk = 1 << 20

// Name implements Reader.
func (a *Audit) Name() string {
	if a.Label != "" {
		return a.Label
	}
	return "audit"
}

func (a *Audit) parse(line string) (logblock.Event, bool) {
	if a.Parse != nil {
		return a.Parse(line)
	}
	return ParseAudit(line)
}

// Read implements Reader.
func (a *Audit) Read(_ context.Context, cursor string, since time.Time, limit int) ([]logblock.Event, string, error) {
	files, err := a.Files()
	if err != nil {
		return nil, cursor, err
	}
	if len(files) == 0 {
		return nil, cursor, nil
	}
	if a.Close {
		defer func() {
			for _, f := range files {
				_ = f.Close()
			}
		}()
	}
	type pos struct {
		f   *os.File
		ino uint64
		sz  int64
		fp  string
	}
	var ps []pos
	for _, f := range files {
		ino, sz, err := inodeSize(f)
		if err != nil {
			continue
		}
		ps = append(ps, pos{f, ino, sz, filePrint(f, sz)})
	}
	wantIno, wantOff, wantFP := parseAuditCursor(cursor)
	same := func(p pos) bool {
		return p.ino == wantIno && (wantFP == "" || p.fp == "" || p.fp == wantFP)
	}
	skipping := false
	if wantIno != 0 {
		for _, p := range ps {
			if same(p) {
				skipping = true
			}
		}
	}
	var evs []logblock.Event
	next := cursor
	for _, p := range ps {
		off := int64(0)
		if skipping {
			if !same(p) {
				continue
			}
			skipping = false
			off = min(wantOff, p.sz) // a truncated file starts over below
			if wantOff > p.sz {
				off = 0
			}
		}
		for off < p.sz && len(evs) < limit {
			buf := make([]byte, min(p.sz-off, chunk))
			n, err := p.f.ReadAt(buf, off)
			if n == 0 {
				if err != nil && err != io.EOF {
					return evs, next, err
				}
				break
			}
			buf = buf[:n]
			consumed := 0
			for len(evs) < limit {
				i := bytes.IndexByte(buf[consumed:], '\n')
				if i < 0 {
					break // an incomplete line waits for the rest
				}
				line := buf[consumed : consumed+i]
				consumed += i + 1
				if e, ok := a.parse(string(line)); ok && !e.Time.Before(since) {
					evs = append(evs, e)
				}
			}
			if consumed == 0 {
				if n < chunk {
					break // the last line has no end yet
				}
				consumed = n // a line longer than a chunk: skip it rather than stall
			}
			off += int64(consumed)
			next = auditCursor(p.ino, off, p.fp)
		}
		if len(evs) >= limit {
			break
		}
		next = auditCursor(p.ino, off, p.fp)
	}
	return evs, next, nil
}

func parseAuditCursor(c string) (ino uint64, off int64, fp string) {
	a, rest, ok := strings.Cut(c, ":")
	if !ok {
		return 0, 0, ""
	}
	b, fp, _ := strings.Cut(rest, ":")
	ino, _ = strconv.ParseUint(a, 10, 64)
	off, _ = strconv.ParseInt(b, 10, 64)
	return ino, off, fp
}

func auditCursor(ino uint64, off int64, fp string) string {
	if fp == "" {
		return fmt.Sprintf("%d:%d", ino, off)
	}
	return fmt.Sprintf("%d:%d:%s", ino, off, fp)
}

// printLen is how much of a file's start the print covers.
const printLen = 256

// filePrint is a hash of a file's first 256 bytes, or "" for a file that does
// not have that many yet (its start is still changing).
func filePrint(f *os.File, size int64) string {
	if size < printLen {
		return ""
	}
	buf := make([]byte, printLen)
	if n, err := f.ReadAt(buf, 0); n < printLen && err != nil {
		return ""
	}
	h := fnv.New64a()
	_, _ = h.Write(buf)
	return strconv.FormatUint(h.Sum64(), 36)
}

// ParseAudit parses one auditd record: "type=SYSCALL msg=audit(1700000000.123:456):
// key=value ...". It never keeps an EXECVE record's arguments in the message:
// they go to the sensitive field "cmdline" (ADR-0060: command lines need
// log.view_sensitive).
func ParseAudit(line string) (logblock.Event, bool) {
	rest, ok := strings.CutPrefix(line, "type=")
	if !ok {
		return logblock.Event{}, false
	}
	typ, rest, ok := strings.Cut(rest, " ")
	if !ok {
		return logblock.Event{}, false
	}
	rest, ok = strings.CutPrefix(rest, "msg=audit(")
	if !ok {
		return logblock.Event{}, false
	}
	stamp, body, ok := strings.Cut(rest, "): ")
	if !ok {
		stamp, body, _ = strings.Cut(rest, "):")
	}
	ts, serial, _ := strings.Cut(stamp, ":")
	sec, frac, _ := strings.Cut(ts, ".")
	s, err := strconv.ParseInt(sec, 10, 64)
	if err != nil {
		return logblock.Event{}, false
	}
	ms, _ := strconv.ParseInt((frac + "000")[:3], 10, 64)
	e := logblock.Event{
		Time: time.Unix(s, ms*int64(time.Millisecond)).UTC(), Source: SourceAudit, ID: typ,
		Level: "info", Fields: map[string]string{"serial": serial},
	}
	// auditd's enriched format puts a GS (0x1d) between the raw fields and
	// the interpreted ones (AUID="root" for auid=0): they are fields of
	// their own, kept as auid_name and so on, never part of a value.
	body = strings.ReplaceAll(body, "\x1d", " ")
	kv := splitKV(body)
	for _, k := range []string{"op", "auid", "uid", "gid", "ses", "pid", "exe", "comm", "key", "res", "acct", "addr", "hostname", "terminal", "syscall", "success"} {
		if v, ok := kv[k]; ok {
			e.Fields[k] = strings.Trim(v, `"`)
		}
		if v, ok := kv[strings.ToUpper(k)]; ok && k != "ses" && k != "pid" {
			e.Fields[k+"_name"] = strings.Trim(v, `"`)
		}
	}
	if strings.Contains(kv["res"], "fail") || strings.HasPrefix(typ, "ANOM_") || kv["success"] == "no" {
		e.Level = "warn"
	}
	if typ == "EXECVE" {
		e.Message = "EXECVE"
		e.Sensitive = map[string]string{"cmdline": execve(kv)}
		return e, true
	}
	e.Message = typ + " " + body
	return e, true
}

// splitKV reads key=value pairs, a value being quoted or running to a space.
func splitKV(s string) map[string]string {
	out := map[string]string{}
	for len(s) > 0 {
		s = strings.TrimLeft(s, " ")
		eq := strings.IndexByte(s, '=')
		if eq < 0 {
			break
		}
		k := s[:eq]
		s = s[eq+1:]
		var v string
		if strings.HasPrefix(s, `"`) {
			end := strings.IndexByte(s[1:], '"')
			if end < 0 {
				v, s = s, ""
			} else {
				v, s = s[:end+2], s[end+2:]
			}
		} else if sp := strings.IndexByte(s, ' '); sp >= 0 {
			v, s = s[:sp], s[sp+1:]
		} else {
			v, s = s, ""
		}
		if !strings.ContainsAny(k, " ") {
			out[k] = v
		}
	}
	return out
}

// execve joins a0, a1, ... of an EXECVE record, decoding the hex auditd uses
// for arguments with spaces or unprintable bytes.
func execve(kv map[string]string) string {
	n, _ := strconv.Atoi(kv["argc"])
	n = min(n, 64)
	var parts []string
	for i := range n {
		v := kv["a"+strconv.Itoa(i)]
		if q := strings.Trim(v, `"`); len(q) != len(v) {
			parts = append(parts, q)
		} else if b, ok := unhex(v); ok {
			parts = append(parts, string(b))
		} else {
			parts = append(parts, v)
		}
	}
	return strings.Join(parts, " ")
}

func unhex(s string) ([]byte, bool) {
	if len(s) == 0 || len(s)%2 != 0 {
		return nil, false
	}
	b := make([]byte, len(s)/2)
	for i := range b {
		v, err := strconv.ParseUint(s[2*i:2*i+2], 16, 8)
		if err != nil {
			return nil, false
		}
		if v == 0 {
			v = ' ' // auditd separates a command line's arguments with NULs
		}
		b[i] = byte(v)
	}
	return b, true
}
