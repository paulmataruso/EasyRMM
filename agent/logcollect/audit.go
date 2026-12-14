package logcollect

import (
	"bytes"
	"context"
	"fmt"
	"hash/fnv"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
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

	noted bool // a truncation that lost lines was already logged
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
	var ps []filePos
	for _, f := range files {
		ino, sz, err := inodeSize(f)
		if err != nil {
			continue
		}
		ps = append(ps, filePos{f, ino, sz, filePrint(f, sz)})
	}
	wantIno, wantOff, wantFP, tail := parseAuditCursor(cursor)
	// emptied: the live file has the inode that was read but starts with other
	// bytes, and a rotated copy starts with the bytes that were read. That is a
	// copytruncate whose new lines are at least as long as what was read
	// before (then the file is not smaller than the offset), not an inode that
	// was given to a new file: the copy is read from the offset, once.
	emptied := func(p filePos) bool {
		return p.ino == wantIno && tail.ino == 0 && wantFP != "" && p.fp != "" && !printMatches(p, wantFP) &&
			findCopy(ps, p, wantOff, wantFP) != nil
	}
	same := func(p filePos) bool {
		return p.ino == wantIno && (wantFP == "" || p.fp == "" || printMatches(p, wantFP) || p.sz < wantOff || tail.ino != 0 || emptied(p))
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
	// readFrom reads p from off to its end or the limit and returns where it
	// got to; cur makes the cursor after each step.
	readFrom := func(p filePos, off int64, cur func(off int64) string) (int64, error) {
		for off < p.sz && len(evs) < limit {
			buf := make([]byte, min(p.sz-off, chunk))
			n, err := p.f.ReadAt(buf, off)
			if n == 0 {
				if err != nil && err != io.EOF {
					return off, err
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
			next = cur(off)
		}
		return off, nil
	}
	for _, p := range ps {
		off := int64(0)
		if skipping {
			if !same(p) {
				continue
			}
			skipping = false
			off = min(wantOff, p.sz) // a truncated file starts over below
			if wantOff > p.sz || tail.ino != 0 || emptied(p) {
				off = 0
				// copytruncate: what the reader had not yet read when the
				// file was emptied is now only in the copy (ADR-0114).
				if t, tailOff, ok := a.rotatedTail(ps, p, tail, wantOff, wantFP); ok {
					liveCur := func(o int64) string {
						return auditCursor(p.ino, wantOff, wantFP) + fmt.Sprintf(":%d:%d", t.ino, o)
					}
					end, err := readFrom(t, tailOff, liveCur)
					if err != nil {
						return evs, next, err
					}
					if end < t.sz {
						break // the limit: the rest of the copy next time
					}
					next = auditCursor(p.ino, 0, p.fp)
				}
			}
		}
		var err error
		off, err = readFrom(p, off, func(o int64) string { return auditCursor(p.ino, o, p.fp) })
		if err != nil {
			return evs, next, err
		}
		if len(evs) >= limit {
			break
		}
		next = auditCursor(p.ino, off, p.fp)
	}
	return evs, next, nil
}

// filePos is an open file with its inode, size and print.
type filePos struct {
	f   *os.File
	ino uint64
	sz  int64
	fp  string
}

// tailState is a read of a rotated copy that began and did not finish.
type tailState struct {
	ino uint64
	off int64
}

// maxTail bounds what is read from a rotated copy after a truncation: more
// than this is not a few lines before a copytruncate but another file.
const maxTail = 16 << 20

// truncationsLost counts truncations (copytruncate) after which no rotated
// copy matched, so that the lines written since the last read were not read.
var truncationsLost atomic.Int64

// TruncationsLost is how many truncations lost lines, since the process began.
func TruncationsLost() int64 { return truncationsLost.Load() }

// compressed names the suffixes of rotated copies the reader does not read.
var compressed = []string{".gz", ".xz", ".zst", ".bz2", ".lz4", ".z"}

// rotatedTail finds where the unread part of a truncated file went: the
// newest uncompressed sibling of the same base name, at least as long as the
// offset and starting with the bytes the reader fingerprinted. When the read
// of one was begun (tail), it is that file, from where it got to. It reports
// false, and notes the loss once, when none matches.
func (a *Audit) rotatedTail(all []filePos, live filePos, tail tailState, wantOff int64, wantFP string) (filePos, int64, bool) {
	if tail.ino != 0 {
		for _, t := range all {
			if t.ino == tail.ino && t.ino != live.ino {
				return t, min(tail.off, t.sz), true
			}
		}
		return filePos{}, 0, false
	}
	found := findCopy(all, live, wantOff, wantFP)
	if found == nil {
		truncationsLost.Add(1)
		if !a.noted {
			a.noted = true
			slog.Warn("a log file was truncated and no rotated copy had the lines not yet read", "file", live.f.Name(), "reader", a.Label)
		}
		return filePos{}, 0, false
	}
	return *found, wantOff, true
}

// findCopy returns the newest rotated copy of live that is at least as long
// as the offset and starts with the bytes the reader fingerprinted, or nil.
func findCopy(all []filePos, live filePos, wantOff int64, wantFP string) *filePos {
	base := filepath.Base(live.f.Name())
	var found *filePos
	if wantFP != "" {
		for i := range all {
			t := all[i]
			if t.ino == live.ino || !isSibling(filepath.Base(t.f.Name()), base) {
				continue
			}
			if isCompressed(t.f.Name()) || t.sz < wantOff || t.sz-wantOff > maxTail || !printMatches(t, wantFP) {
				continue
			}
			found = &all[i] // the files come oldest first: the last match is the newest
		}
	}
	return found
}

func parseAuditCursor(c string) (ino uint64, off int64, fp string, tail tailState) {
	a, rest, ok := strings.Cut(c, ":")
	if !ok {
		return 0, 0, "", tailState{}
	}
	b, rest, _ := strings.Cut(rest, ":")
	fp, rest, _ = strings.Cut(rest, ":")
	if rest != "" {
		ti, to, _ := strings.Cut(rest, ":")
		tail.ino, _ = strconv.ParseUint(ti, 10, 64)
		tail.off, _ = strconv.ParseInt(to, 10, 64)
	}
	ino, _ = strconv.ParseUint(a, 10, 64)
	off, _ = strconv.ParseInt(b, 10, 64)
	return ino, off, fp, tail
}

func auditCursor(ino uint64, off int64, fp string) string {
	if fp == "" {
		return fmt.Sprintf("%d:%d", ino, off)
	}
	return fmt.Sprintf("%d:%d:%s", ino, off, fp)
}

// printLen is how much of a file's start the print covers.
const printLen = 256

// filePrint is a hash of a file's first 256 bytes. A file with fewer bytes
// than that (a quiet server's log) is printed over what it has, as
// "s<length>.<hash>", so that its rotated copy can still be recognized; an
// empty file has no print.
func filePrint(f *os.File, size int64) string {
	if size <= 0 {
		return ""
	}
	n := min(size, printLen)
	h, ok := hashStart(f, n)
	if !ok {
		return ""
	}
	if n < printLen {
		return "s" + strconv.FormatInt(n, 10) + "." + h
	}
	return h
}

func hashStart(f *os.File, n int64) (string, bool) {
	buf := make([]byte, n)
	if got, err := f.ReadAt(buf, 0); int64(got) < n && err != nil {
		return "", false
	}
	h := fnv.New64a()
	_, _ = h.Write(buf)
	return strconv.FormatUint(h.Sum64(), 36), true
}

// printMatches says whether a file starts as the print want says. A short
// print covers the file's length when it was made: the file now is longer,
// and only that start of it is compared.
func printMatches(p filePos, want string) bool {
	if rest, ok := strings.CutPrefix(want, "s"); ok {
		l, h, _ := strings.Cut(rest, ".")
		n, err := strconv.ParseInt(l, 10, 64)
		if err != nil || n <= 0 || p.sz < n {
			return false
		}
		got, ok := hashStart(p.f, n)
		return ok && got == h
	}
	return p.fp == want
}

// isSibling says whether name is a rotated copy of base: base.1, base.old,
// base-20261212 (dateext).
func isSibling(name, base string) bool {
	return strings.HasPrefix(name, base+".") || strings.HasPrefix(name, base+"-")
}

// isCompressed says whether a file is a compressed rotated copy.
func isCompressed(name string) bool {
	low := strings.ToLower(name)
	for _, c := range compressed {
		if strings.HasSuffix(low, c) {
			return true
		}
	}
	return false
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
