package jobs

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/csv"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/eventrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Exports and downloads of the event viewer (ADR-0068, Export): CSV and JSON
// lines of events a person may see, built by the server from a result it
// holds; and the files a run handed back, served as a download only, after
// the record of it is written.

// FileDownload is what an export or download serves.
type FileDownload struct {
	ContentType string
	Filename    string
	// Length is the size in bytes, or -1 when it is not known before the
	// download is made (a CSV made from a file).
	Length int64
	// Stream writes the body.
	Stream func(w io.Writer) error
}

// Formats of a download.
const (
	FormatCSV   = "csv"
	FormatJSONL = "jsonl"
	FormatZip   = "zip"
)

// csvColumns are the columns of a CSV export, in order.
var csvColumns = []string{"Time (UTC)", "Computer", "Log", "Record", "Level", "Provider", "Event ID", "Task", "User", "Message", "Data"}

// csvCell neutralizes a cell a spreadsheet would read as a formula: one that
// begins with =, +, -, @, a tab or a carriage return gets a leading '
// (ADR-0060's exports do the same).
func csvCell(s string) string {
	if s != "" && strings.ContainsRune("=+-@\t\r", rune(s[0])) {
		return "'" + s
	}
	return s
}

func eventLevel(e eventrules.Event) string {
	if e.LevelName != "" {
		return e.LevelName
	}
	return strconv.Itoa(e.Level)
}

func eventRow(e eventrules.Event) []string {
	var data []string
	for _, d := range e.Data {
		v := d.Value
		if d.Hidden {
			v = "[hidden]"
		}
		name := d.Name
		if name == "" {
			name = "value"
		}
		data = append(data, name+"="+v)
	}
	msg := e.Message
	if e.MessageHidden {
		msg = "[hidden]"
	}
	task := e.TaskName
	if task == "" {
		task = strconv.Itoa(e.Task)
	}
	row := []string{e.Time, e.Computer, e.Log, strconv.FormatInt(e.Record, 10), eventLevel(e), e.Provider, strconv.Itoa(e.ID), task, userOf(e), msg, strings.Join(data, "; ")}
	for i := range row {
		row[i] = csvCell(row[i])
	}
	return row
}

func userOf(e eventrules.Event) string {
	if e.User != "" {
		return e.User
	}
	return e.UserSID
}

// writeCSV writes events as CSV with a header row.
func writeCSV(w io.Writer, events []eventrules.Event) error {
	cw := csv.NewWriter(w)
	if err := cw.Write(csvColumns); err != nil {
		return err
	}
	for _, e := range events {
		if err := cw.Write(eventRow(e)); err != nil {
			return err
		}
	}
	cw.Flush()
	return cw.Error()
}

func writeJSONL(w io.Writer, events []eventrules.Event) error {
	for _, e := range events {
		b, err := marshalNoEscape(e)
		if err != nil {
			return err
		}
		if _, err := w.Write(append(b, '\n')); err != nil {
			return err
		}
	}
	return nil
}

func eventsFileName(device string, now time.Time, ext string) string {
	var b strings.Builder
	for _, c := range device {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_' {
			b.WriteRune(c)
		} else {
			b.WriteByte('-')
		}
	}
	return "events-" + b.String() + "-" + now.UTC().Format("20060102-150405") + ext
}

// ExportEventlogResult serves the events of a run's result as CSV or JSON
// lines: all of them, or those named as "log:record". It reads the result with
// every check a read has, so a person gets only what they may see, and records
// eventlog.export.
func (s *Service) ExportEventlogResult(ctx context.Context, c access.Caller, run uuid.UUID, format string, selected []string) (*FileDownload, error) {
	if format != FormatCSV && format != FormatJSONL {
		return nil, apperr.Invalid("format", "Use csv or jsonl.")
	}
	v, err := s.ReadEventlogResult(ctx, c, run)
	if err != nil {
		return nil, err
	}
	if v.State != "reported" || v.Op != eventrules.OpQuery && v.Op != eventrules.OpExport {
		return nil, apperr.Conflict("nothing_to_export", "This run has no events to export.")
	}
	events := v.Events
	if len(selected) > 0 {
		want := map[string]bool{}
		for _, k := range selected {
			want[strings.ToLower(k)] = true
		}
		var keep []eventrules.Event
		for _, e := range events {
			if want[strings.ToLower(e.Log+":"+strconv.FormatInt(e.Record, 10))] {
				keep = append(keep, e)
			}
		}
		events = keep
	}
	if len(events) == 0 {
		return nil, apperr.Conflict("nothing_to_export", "None of those events is in this result.")
	}
	var org, site, device uuid.UUID
	var devName string
	if err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT r.organization_id, r.site_id, r.device_id, d.name FROM job_runs r JOIN devices d ON d.id = r.device_id WHERE r.id = $1`, run).
			Scan(&org, &site, &device, &devName)
	}); err != nil {
		return nil, err
	}
	details := map[string]any{"device": devName, "run": run.String(), "format": format, "events": len(events), "selected": len(selected) > 0,
		"sensitive": v.Sensitive}
	if err := s.recordFileDownload(ctx, c.Actor, org, site, device, details); err != nil {
		return nil, err
	}
	ext, ctype, write := ".csv", "text/csv; charset=utf-8", func(w io.Writer) error { return writeCSV(w, events) }
	if format == FormatJSONL {
		ext, ctype, write = ".jsonl", "application/x-ndjson", func(w io.Writer) error { return writeJSONL(w, events) }
	}
	return &FileDownload{ContentType: ctype, Filename: eventsFileName(devName, s.now(), ext), Length: -1, Stream: write}, nil
}

// fileInfo is what a download reads of a file's row and its run's input.
type fileInfo struct {
	id                 uuid.UUID
	run                uuid.UUID
	kind, name, status string
	reason             string
	size               int64
	sha                string
	asker              *uuid.UUID
	org, site, device  uuid.UUID
	deviceName         string
	events             int64
	input              eventrules.Input
}

// DownloadEventlogFile serves a file a run handed back. A file of lines is its
// asker's, with eventlog.view, and is served as it was checked or as CSV; an
// .evtx is its asker's, and a backup is anyone's with eventlog.manage on the
// device; both need permission to see sensitive data and a step-up. The record
// is written first, and the chunks are each read in a short transaction of
// their own, the SHA-256 checked as the file streams.
func (s *Service) DownloadEventlogFile(ctx context.Context, c access.Caller, id uuid.UUID, format string) (*FileDownload, error) {
	var f fileInfo
	// The row is read in the caller's scope, so that a file of a device they
	// cannot see is not found; the run's input is read by the system after.
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT f.id, f.run_id, f.kind, f.name, f.status, f.reason, coalesce(f.final_size, 0), coalesce(f.final_sha256, ''), f.asker_id,
				f.organization_id, f.site_id, f.device_id, d.name, coalesce(f.event_count, 0)
			FROM eventlog_files f JOIN devices d ON d.id = f.device_id WHERE f.id = $1 AND f.kind IS NOT NULL`, id).
			Scan(&f.id, &f.run, &f.kind, &f.name, &f.status, &f.reason, &f.size, &f.sha, &f.asker, &f.org, &f.site, &f.device, &f.deviceName, &f.events)
	})
	if err == nil {
		err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			var raw []byte
			if err := tx.QueryRow(ctx, `SELECT job_input FROM easyrmm_job_run_input_system($1)`, f.run).Scan(&raw); err != nil {
				return err
			}
			var derr error
			f.input, derr = eventrules.DecodeInput(raw)
			return derr
		})
	}
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	site := rbac.Site(f.org, f.site)
	holdsSens := c.IsSystem() || c.Can(rbac.PermLogViewSensitive, rbac.Org(f.org))
	mine := c.IsSystem() || f.asker != nil && *f.asker == c.Actor.ID
	stepUp := false
	switch f.kind {
	case eventrules.FileJSONL:
		if !mine || !c.IsSystem() && !c.Can(rbac.PermEventlogView, site) || f.input.Sensitive && !holdsSens {
			return nil, apperr.Forbidden()
		}
		if format == "" {
			format = FormatJSONL
		}
		if format != FormatJSONL && format != FormatCSV {
			return nil, apperr.Invalid("format", "Use csv or jsonl.")
		}
	case eventrules.FileEvtx:
		if !mine || !c.IsSystem() && !c.Can(rbac.PermEventlogView, site) || !holdsSens {
			return nil, apperr.Forbidden()
		}
		format, stepUp = FormatZip, true
	case eventrules.FileBackup:
		perm := rbac.PermEventlogManage
		if len(f.input.Channels) == 1 && isSecurityChannel(f.input.Channels[0]) {
			perm = rbac.PermEventlogClearSecurity
		}
		if !c.IsSystem() && !c.Can(perm, rbac.Org(f.org)) && !c.Can(perm, site) || !holdsSens {
			return nil, apperr.Forbidden()
		}
		format, stepUp = FormatZip, true
	default:
		return nil, apperr.NotFound()
	}
	switch f.status {
	case FileReady:
	case FileRefused:
		return nil, apperr.Conflict("file_refused", f.reason)
	default:
		return nil, apperr.Conflict("file_not_ready", "The file is not ready yet.")
	}
	if stepUp {
		if s.stepUp == nil {
			return nil, apperr.Conflict("step_up_required", "This download needs step-up authentication, which is not available here.")
		}
		if err := s.stepUp.VerifyStepUp(ctx); err != nil {
			return nil, err
		}
	}
	details := map[string]any{"device": f.deviceName, "run": f.run.String(), "file": f.name, "kind": f.kind, "format": format, "size": f.size,
		"events": f.events, "sensitive": f.input.Sensitive, "steppedUp": stepUp}
	if len(f.input.Channels) == 1 {
		details["channel"] = f.input.Channels[0]
	}
	if err := s.recordFileDownload(ctx, c.Actor, f.org, f.site, f.device, details); err != nil {
		return nil, err
	}
	switch {
	case f.kind == eventrules.FileJSONL && format == FormatCSV:
		return &FileDownload{ContentType: "text/csv; charset=utf-8", Filename: strings.TrimSuffix(f.name, ".jsonl.gz") + ".csv", Length: -1,
			Stream: func(w io.Writer) error { return s.streamCSV(ctx, f, w) }}, nil
	case f.kind == eventrules.FileJSONL:
		return &FileDownload{ContentType: "application/gzip", Filename: f.name, Length: f.size, Stream: func(w io.Writer) error { return s.streamFile(ctx, f, w) }}, nil
	}
	return &FileDownload{ContentType: "application/zip", Filename: f.name, Length: f.size, Stream: func(w io.Writer) error { return s.streamFile(ctx, f, w) }}, nil
}

// finalPart is the part a file is served from: a file of lines is the checked
// output; an .evtx or a backup is the file as it arrived.
func (f fileInfo) finalPart() string {
	if f.kind == eventrules.FileJSONL {
		return "final"
	}
	return "staged"
}

// streamFile writes a file's chunks in order, each read in a short transaction
// of its own, and checks the whole against the SHA-256 kept with it.
func (s *Service) streamFile(ctx context.Context, f fileInfo, w io.Writer) error {
	r := &downloadReader{ctx: ctx, s: s, f: f}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(w, h), r)
	if err != nil {
		return err
	}
	if n != f.size || hex.EncodeToString(h.Sum(nil)) != f.sha {
		s.log.Error("jobs: an exported file does not match its SHA-256 as it streams", "file", f.id)
		return errors.New("the file does not match its checksum")
	}
	return nil
}

type downloadReader struct {
	ctx context.Context
	s   *Service
	f   fileInfo
	idx int
	buf []byte
}

func (d *downloadReader) Read(p []byte) (int, error) {
	for len(d.buf) == 0 {
		if int64(d.idx)*agentproto.FileChunk >= d.f.size {
			return 0, io.EOF
		}
		err := d.s.db.ReadTx(d.ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(d.ctx, `SELECT data FROM eventlog_file_chunks WHERE file_id = $1 AND part = $2 AND idx = $3`, d.f.id, d.f.finalPart(), d.idx).Scan(&d.buf)
		})
		if err != nil {
			return 0, err
		}
		d.idx++
	}
	n := copy(p, d.buf)
	d.buf = d.buf[n:]
	return n, nil
}

// streamCSV makes the CSV from the checked file of lines.
func (s *Service) streamCSV(ctx context.Context, f fileInfo, w io.Writer) error {
	// The checked file is verified whole first as it is read.
	raw := &downloadReader{ctx: ctx, s: s, f: f}
	h := sha256.New()
	gz, err := gzip.NewReader(io.TeeReader(raw, h))
	if err != nil {
		return err
	}
	cw := csv.NewWriter(w)
	if err := cw.Write(csvColumns); err != nil {
		return err
	}
	sc := bufio.NewScanner(gz)
	sc.Buffer(make([]byte, 0, lineBufferStart), eventrules.ExportLineBytes+1)
	for sc.Scan() {
		var e eventrules.Event
		if err := json.NewDecoder(bytes.NewReader(sc.Bytes())).Decode(&e); err != nil {
			return fmt.Errorf("a line of the file is not an event: %w", err)
		}
		if err := cw.Write(eventRow(e)); err != nil {
			return err
		}
	}
	if err := sc.Err(); err != nil {
		return err
	}
	cw.Flush()
	if err := cw.Error(); err != nil {
		return err
	}
	// Drain what the gzip reader left, so that the checksum covers every byte.
	_, _ = io.Copy(io.Discard, io.TeeReader(raw, h))
	if hex.EncodeToString(h.Sum(nil)) != f.sha {
		s.log.Error("jobs: an exported file does not match its SHA-256 as it streams", "file", f.id)
		return errors.New("the file does not match its checksum")
	}
	return nil
}
