//go:build live

package pkgindex

import (
	"context"
	"testing"
	"time"
)

// Run by hand against the real hosts: go test -tags live -run TestLive -v ./server/internal/pkgindex/
// It proves the file names, formats and compression of upstream as they are today.
func TestLive(t *testing.T) {
	f := &fetcher{version: "live-test"}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Minute)
	defer cancel()
	report := func(name string, rows []Row, err error) {
		if err != nil {
			t.Errorf("%s: %v", name, err)
			return
		}
		sample := rows[0]
		t.Logf("%s: %d rows, e.g. %+v", name, len(rows), sample)
		if len(rows) < 1000 {
			t.Errorf("%s: only %d rows", name, len(rows))
		}
	}
	rows, _, err := f.fetchWinget(ctx, nil)
	report("winget", rows, err)
	rows, _, err = f.fetchApt(ctx, "debian:12", nil)
	report("apt debian:12", rows, err)
	rows, _, err = f.fetchDnf(ctx, "fedora:43", nil)
	report("dnf fedora:43", rows, err)
	rows, _, err = f.fetchDnf(ctx, "almalinux:9", nil)
	report("dnf almalinux:9", rows, err)
	resp, err := f.get(ctx, chocoFeedURL, "")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	page, next, err := parseChocoPage(resp.Body)
	if err != nil || len(page) < 10 || next == "" {
		t.Fatalf("choco page: %d rows next=%q err=%v", len(page), next, err)
	}
	t.Logf("choco first page: %d rows, next %q", len(page), next)
}
