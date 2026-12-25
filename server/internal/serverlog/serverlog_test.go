package serverlog

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"
)

// untimed drops the time, so two loggers' output can be compared.
func untimed(w *bytes.Buffer) *slog.Logger {
	return slog.New(slog.NewJSONHandler(w, &slog.HandlerOptions{Level: slog.LevelInfo, ReplaceAttr: func(groups []string, a slog.Attr) slog.Attr {
		if len(groups) == 0 && a.Key == slog.TimeKey {
			return slog.Attr{}
		}
		return a
	}}))
}

func say(log *slog.Logger) {
	log.Debug("not at this level")
	log.With("request_id", "abc").WithGroup("g").With("a", 1).WithGroup("").Info("grouped", "b", "two", slog.Group("h", "c", true))
	log.WithGroup("x").Warn("careful", "password", "hunter2")
}

func taken(t *testing.T, r *Recorder) []entry {
	t.Helper()
	var out []entry
	for len(r.queue) > 0 {
		out = append(out, <-r.queue)
	}
	return out
}

func TestWrapRecordsAndLeavesTheOutputAsItWas(t *testing.T) {
	var plain, wrapped bytes.Buffer
	say(untimed(&plain))
	r := NewRecorder()
	say(r.Wrap(untimed(&wrapped)))
	if plain.String() != wrapped.String() {
		t.Fatalf("the output changed:\n%s\n%s", plain.String(), wrapped.String())
	}
	got := taken(t, r)
	if len(got) != 2 {
		t.Fatalf("%d lines", len(got))
	}
	if e := got[0]; e.message != "grouped" || e.request != "abc" || e.level != 0 || string(e.attrs) != `{"g.a":1,"g.b":"two","g.h.c":true}` {
		t.Errorf("%+v %s", e, e.attrs)
	}
	if e := got[1]; e.level != 4 || string(e.attrs) != `{"x.password":"[redacted]"}` {
		t.Errorf("%+v %s", e, e.attrs)
	}
}

type named struct {
	Name     string `json:"name"`
	Password string `json:"password"`
	Note     []any  `json:"note"`
}

type unwritable struct{ C chan int }

func TestSecretsAreRemoved(t *testing.T) {
	r := NewRecorder()
	log := r.Wrap(slog.New(slog.NewTextHandler(io.Discard, nil)))
	log.Error("GET https://user:pw@host.example/x?token=aaa&n=1 failed",
		"error", errors.New(`Get "https://h.example/cb?code=bbb#access_token=ccc": refused`),
		"header", "Bearer abcdefghij.klm", "client_secret", "ddd", "token_id", "kept", "token_status", "active",
		"value", named{Name: "n", Password: "eee", Note: []any{"?sig=fff", 1}}, "odd", unwritable{},
		"path", "/qa/ggg/download", "duration", time.Second, "at", time.Unix(0, 0).UTC(), "n", uint64(7), "f", 1.5,
		"nul", "a\x00b\xff")
	log.Info("http request", "request_id", "r", "method", "GET", "path", "/api/v1/ca-backup-downloads/hhh", "status", 200, "duration_ms", int64(3))
	log.Info("a status that is not a number", "status", "down")
	got := taken(t, r)
	all := got[0].message + string(got[0].attrs) + got[0].path + got[1].path
	for _, secret := range []string{"pw@", "aaa", "bbb", "ccc", "abcdefghij", "ddd", "eee", "fff", "ggg", "hhh"} {
		if strings.Contains(all, secret) {
			t.Errorf("%q is in %s", secret, all)
		}
	}
	var attrs map[string]any
	if err := json.Unmarshal(got[0].attrs, &attrs); err != nil {
		t.Fatal(err)
	}
	if attrs["token_id"] != "kept" || attrs["token_status"] != "active" || attrs["nul"] != "ab\uFFFD" || attrs["duration"] != "1s" {
		t.Errorf("%v", attrs)
	}
	if got[0].path != "/qa/[redacted]/download" {
		t.Errorf("path %q", got[0].path)
	}
	if e := got[1]; e.status == nil || *e.status != 200 || e.duration == nil || *e.duration != 3 || e.method != "GET" {
		t.Errorf("%+v", e)
	}
	if e := got[2]; e.status != nil || string(e.attrs) != `{"status":"down"}` {
		t.Errorf("%+v %s", e, e.attrs)
	}
}

func TestLongLinesAreCut(t *testing.T) {
	r := NewRecorder()
	log := r.Wrap(slog.New(slog.NewTextHandler(io.Discard, nil)))
	log.Info(strings.Repeat("é", maxMessage), "stack", strings.Repeat("x", 2*maxAttrs))
	e := taken(t, r)[0]
	if len(e.message) > maxMessage+len("…") || !json.Valid(e.attrs) || len(e.attrs) > maxAttrs {
		t.Errorf("message %d, attrs %d", len(e.message), len(e.attrs))
	}
}

// A full queue must not hold up the code that logs: nothing reads it here.
func TestAFullQueueDropsAndCounts(t *testing.T) {
	r := NewRecorder()
	log := r.Wrap(slog.New(slog.NewTextHandler(io.Discard, nil)))
	if d := r.Dropped(); d.Count != 0 || d.Since != nil {
		t.Fatalf("%+v", d)
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		for range queueSize + 25 {
			log.Info("line")
		}
	}()
	select {
	case <-done:
	case <-time.After(time.Minute):
		t.Fatal("logging blocked")
	}
	if d := r.Dropped(); d.Count != 25 || d.Since == nil {
		t.Errorf("%+v", d)
	}
}

func TestLevelNames(t *testing.T) {
	for l, want := range map[int]string{-4: "debug", 0: "info", 2: "info", 4: "warn", 8: "error", 12: "error"} {
		if got := levelName(l); got != want {
			t.Errorf("%d is %q", l, got)
		}
	}
	if (&Store{}).Dropped().Count != 0 {
		t.Error("a store without a recorder has lost nothing")
	}
}
