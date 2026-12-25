// Package serverlog keeps the server's own log lines in the database, so that
// a super administrator can read them in the console (ADR-0124).
//
// A Recorder wraps the process's slog handler: every line still goes to that
// handler unchanged, and a copy, with secrets removed, waits in a bounded
// queue that Run writes to the server_log table in batches. Logging never
// waits for the database; when the queue is full the copy is dropped and
// counted.
package serverlog

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

const (
	// queueSize is how many lines wait for the database at most. Lines logged
	// before the database is open wait here too.
	queueSize = 10_000
	// batchSize is the most lines one insert writes.
	batchSize = 500
	// flushEvery is how long a line waits for a batch to fill.
	flushEvery = time.Second
	// maxMessage and maxAttrs bound one stored line, in bytes.
	maxMessage = 4 << 10
	maxAttrs   = 16 << 10
)

// Dropped says how many lines the database did not get, and since when.
type Dropped struct {
	Count int64      `json:"count"`
	Since *time.Time `json:"since,omitempty"`
}

// entry is one line waiting to be written.
type entry struct {
	at       time.Time
	level    int
	message  string
	attrs    []byte
	request  string
	method   string
	path     string
	status   *int64
	duration *int64
}

// Recorder is the queue between the logger and the database. Make one with
// NewRecorder.
type Recorder struct {
	queue   chan entry
	dropped atomic.Int64
	mu      sync.Mutex
	since   time.Time
	// report says that writing failed. It must be a logger that does not
	// record, or a failure would log itself for ever.
	report *slog.Logger
	// flush is how long a line waits for a batch; tests shorten it.
	flush time.Duration
}

// NewRecorder makes a Recorder.
func NewRecorder() *Recorder {
	return &Recorder{queue: make(chan entry, queueSize), report: slog.New(slog.DiscardHandler), flush: flushEvery}
}

// Wrap returns a logger that writes everything log writes, where log writes
// it, and records a copy. Its failures to record are reported to log alone.
func (r *Recorder) Wrap(log *slog.Logger) *slog.Logger {
	r.report = log
	return slog.New(&handler{next: log.Handler(), rec: r})
}

// Dropped counts the lines lost since the server started.
func (r *Recorder) Dropped() Dropped {
	d := Dropped{Count: r.dropped.Load()}
	if d.Count > 0 {
		r.mu.Lock()
		since := r.since
		r.mu.Unlock()
		d.Since = &since
	}
	return d
}

func (r *Recorder) drop(n int) {
	r.mu.Lock()
	if r.since.IsZero() {
		r.since = time.Now()
	}
	r.mu.Unlock()
	r.dropped.Add(int64(n))
}

// add queues a line without ever waiting.
func (r *Recorder) add(e entry) {
	select {
	case r.queue <- e:
	default:
		r.drop(1)
	}
}

// Run writes queued lines to the database until ctx ends, then writes what is
// still waiting, giving up after five seconds.
func (r *Recorder) Run(ctx context.Context, db *database.DB) {
	tick := time.NewTicker(r.flush)
	defer tick.Stop()
	var batch []entry
	var failing bool
	write := func(ctx context.Context) {
		if len(batch) == 0 {
			return
		}
		err := insert(ctx, db, batch)
		switch {
		case err == nil:
			batch, failing = batch[:0], false
			return
		case rejected(err):
			// Writing the same lines again would fail the same way.
			r.drop(len(batch))
			batch = batch[:0]
		}
		// Otherwise the batch is kept for the next try, and the queue behind
		// it fills and drops. One report per outage.
		if !failing && ctx.Err() == nil {
			r.report.Error("server log: writing to the database failed", "error", err)
		}
		failing = true
	}
	for {
		// A full batch waits for the ticker only when writing it just failed.
		in := r.queue
		if len(batch) >= batchSize {
			in = nil
		}
		select {
		case e := <-in:
			if batch = append(batch, e); len(batch) == batchSize {
				write(ctx)
			}
		case <-tick.C:
			write(ctx)
		case <-ctx.Done():
			last, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
			defer cancel()
			for last.Err() == nil {
				for len(batch) < batchSize && len(r.queue) > 0 {
					batch = append(batch, <-r.queue)
				}
				if len(batch) == 0 {
					return
				}
				n := len(batch)
				if write(last); len(batch) == n {
					return
				}
			}
			return
		}
	}
}

// rejected reports an error the database gives for these rows themselves.
func rejected(err error) bool {
	var pg *pgconn.PgError
	return errors.As(err, &pg) && (strings.HasPrefix(pg.Code, "22") || strings.HasPrefix(pg.Code, "23"))
}

// insert writes a batch in one statement. (COPY is not possible on a table
// with row-level security.)
func insert(ctx context.Context, db *database.DB, batch []entry) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	n := len(batch)
	var (
		at       = make([]time.Time, n)
		level    = make([]int32, n)
		message  = make([]string, n)
		attrs    = make([]string, n)
		request  = make([]string, n)
		method   = make([]string, n)
		path     = make([]string, n)
		status   = make([]*int64, n)
		duration = make([]*int64, n)
	)
	for i, e := range batch {
		at[i], level[i], message[i], attrs[i] = e.at, int32(max(math.MinInt32, min(e.level, math.MaxInt32))), e.message, string(e.attrs)
		request[i], method[i], path[i], status[i], duration[i] = e.request, e.method, e.path, e.status, e.duration
	}
	return db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO server_log (at, level, message, attrs, request_id, method, path, status, duration_ms)
			SELECT at, level, message, attrs::jsonb, request_id, method, path, status, duration_ms
			FROM unnest($1::timestamptz[], $2::integer[], $3::text[], $4::text[], $5::text[], $6::text[], $7::text[], $8::bigint[], $9::bigint[])
				WITH ORDINALITY AS l(at, level, message, attrs, request_id, method, path, status, duration_ms, n)
			ORDER BY n`, at, level, message, attrs, request, method, path, status, duration)
		return err
	})
}

// handler is the slog.Handler that records beside another.
type handler struct {
	next slog.Handler
	rec  *Recorder
	// attrs are those given to With, their keys already under their groups.
	attrs  []slog.Attr
	groups string
}

func (h *handler) Enabled(ctx context.Context, l slog.Level) bool { return h.next.Enabled(ctx, l) }

func (h *handler) Handle(ctx context.Context, rec slog.Record) error {
	h.rec.add(h.entry(rec))
	return h.next.Handle(ctx, rec)
}

func (h *handler) WithAttrs(attrs []slog.Attr) slog.Handler {
	c := *h
	c.next = h.next.WithAttrs(attrs)
	c.attrs = append([]slog.Attr(nil), h.attrs...)
	for _, a := range attrs {
		a.Key = h.groups + a.Key
		c.attrs = append(c.attrs, a)
	}
	return &c
}

func (h *handler) WithGroup(name string) slog.Handler {
	if name == "" {
		return h
	}
	c := *h
	c.next = h.next.WithGroup(name)
	c.groups += name + "."
	return &c
}

// entry copies a record into what is stored.
func (h *handler) entry(rec slog.Record) entry {
	fields := map[string]any{}
	for _, a := range h.attrs {
		addAttr(fields, "", a)
	}
	rec.Attrs(func(a slog.Attr) bool {
		addAttr(fields, h.groups, a)
		return true
	})
	at := rec.Time
	if at.IsZero() {
		at = time.Now()
	}
	e := entry{at: at, level: int(rec.Level), message: cut(scrub(rec.Message), maxMessage)}
	take := func(key string) string {
		s, ok := fields[key].(string)
		if ok {
			delete(fields, key)
		}
		return s
	}
	number := func(key string) *int64 {
		n, ok := fields[key].(int64)
		if !ok {
			return nil
		}
		delete(fields, key)
		return &n
	}
	e.request, e.method, e.path = take("request_id"), take("method"), redactPath(take("path"))
	// A status that is not a web status stays an attribute: the column is for those.
	if n, ok := fields["status"].(int64); ok && n >= 100 && n <= 999 {
		e.status = number("status")
	}
	e.duration = number("duration_ms")
	b, err := json.Marshal(fields)
	if err != nil || len(b) > maxAttrs {
		b, _ = json.Marshal(map[string]any{"truncated": cut(string(b), maxAttrs/2)})
	}
	e.attrs = b
	return e
}

// addAttr puts one attribute into fields, a group's members under dotted keys.
func addAttr(fields map[string]any, prefix string, a slog.Attr) {
	v := a.Value.Resolve()
	if v.Kind() == slog.KindGroup {
		if a.Key != "" {
			prefix += a.Key + "."
		}
		for _, m := range v.Group() {
			addAttr(fields, prefix, m)
		}
		return
	}
	if a.Key == "" {
		return
	}
	key := clean(prefix + a.Key)
	if secretKey(a.Key) {
		fields[key] = redacted
		return
	}
	switch v.Kind() {
	case slog.KindString:
		fields[key] = scrub(v.String())
	case slog.KindInt64:
		fields[key] = v.Int64()
	case slog.KindUint64:
		fields[key] = v.Uint64()
	case slog.KindBool:
		fields[key] = v.Bool()
	case slog.KindDuration:
		fields[key] = v.Duration().String()
	case slog.KindTime:
		fields[key] = v.Time()
	case slog.KindAny:
		fields[key] = anyValue(v.Any())
	default:
		fields[key] = scrub(v.String())
	}
}

// anyValue is what a value of any type is stored as: an error by its text,
// anything else as its JSON, with secrets removed from both.
func anyValue(x any) any {
	if err, ok := x.(error); ok {
		return scrub(err.Error())
	}
	b, err := json.Marshal(x)
	if err != nil {
		return scrub(fmt.Sprintf("%+v", x))
	}
	var out any
	if err := json.Unmarshal(b, &out); err != nil {
		return scrub(string(b))
	}
	return walk(out)
}

func walk(x any) any {
	switch v := x.(type) {
	case string:
		return scrub(v)
	case []any:
		for i := range v {
			v[i] = walk(v[i])
		}
		return v
	case map[string]any:
		out := make(map[string]any, len(v))
		for k, m := range v {
			if secretKey(k) {
				out[clean(k)] = redacted
			} else {
				out[clean(k)] = walk(m)
			}
		}
		return out
	default:
		return v
	}
}

// clean makes a string one PostgreSQL accepts: valid UTF-8 without NUL.
func clean(s string) string {
	return strings.ReplaceAll(strings.ToValidUTF8(s, "\uFFFD"), "\x00", "")
}

// cut shortens a string to at most n bytes, between characters.
func cut(s string, n int) string {
	if len(s) <= n {
		return s
	}
	for n > 0 && !utf8.RuneStart(s[n]) {
		n--
	}
	return s[:n] + "…"
}
