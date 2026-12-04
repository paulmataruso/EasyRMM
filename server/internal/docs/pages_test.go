package docs

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

func TestPageSaveLimiter(t *testing.T) {
	now := time.Now()
	l := pageLimiter{now: func() time.Time { return now }}
	person := uuid.New()
	for i := range SavesPerMinute {
		if !l.allow(person) {
			t.Fatalf("save %d refused", i)
		}
	}
	if l.allow(person) {
		t.Fatal("the 61st save in a minute was allowed")
	}
	if !l.allow(uuid.New()) {
		t.Fatal("another person was refused")
	}
	now = now.Add(61 * time.Second)
	if !l.allow(person) {
		t.Fatal("not allowed again after a minute")
	}
}

func TestQuotaLevelsAndSizes(t *testing.T) {
	for _, c := range []struct {
		used, quota int64
		want        int
	}{{0, 1000, 0}, {799, 1000, 0}, {800, 1000, 80}, {999, 1000, 80}, {1000, 1000, 100}, {1, 0, 100}, {0, 0, 0}} {
		if got := quotaLevel(c.used, c.quota); got != c.want {
			t.Errorf("quotaLevel(%d, %d) = %d, want %d", c.used, c.quota, got, c.want)
		}
	}
	for n, want := range map[int64]string{12: "12 bytes", 2048: "2.0 KiB", 5 << 20: "5.0 MiB", 3 << 30: "3.0 GiB"} {
		if got := formatBytes(n); got != want {
			t.Errorf("formatBytes(%d) = %q, want %q", n, got, want)
		}
	}
	if cmpName("") != "Someone" || cmpName("Ada") != "Ada" {
		t.Error("cmpName")
	}
}

func TestExportSlotsAndNames(t *testing.T) {
	var e exportState
	org := uuid.New()
	rel, ok := e.take(org)
	if !ok {
		t.Fatal("first export refused")
	}
	if _, ok := e.take(org); ok {
		t.Fatal("a second export of one organization ran")
	}
	rel2, ok := e.take(uuid.New())
	if !ok {
		t.Fatal("a second organization's export refused")
	}
	if _, ok := e.take(uuid.New()); ok {
		t.Fatal("a third export ran in one process")
	}
	rel()
	rel2()
	if _, ok := e.take(org); !ok {
		t.Fatal("a slot was not given back")
	}
	if got := exportName(`../a:b/c*?"<>|` + "\x01"); strings.ContainsAny(got, `/\:*?"<>|`) || strings.HasPrefix(got, ".") {
		t.Errorf("unsafe name %q", got)
	}
	if exportName("") != "untitled" || len([]rune(exportName(strings.Repeat("é", 200)))) != 80 {
		t.Error("export name limits")
	}
}
