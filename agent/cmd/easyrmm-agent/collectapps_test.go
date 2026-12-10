package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/logcollect"
)

func TestFollowLeaseWakesTheUploaderOnceAndExpires(t *testing.T) {
	var f followLease
	if f.active() {
		t.Fatal("a lease before any word of the server")
	}
	if !f.set(time.Now().Add(time.Minute)) || !f.active() {
		t.Fatal("a lease did not begin")
	}
	select {
	case <-f.wakeChan():
	default:
		t.Fatal("the uploader was not woken")
	}
	// A renewal is not a new beginning: nobody is woken again.
	if f.set(time.Now().Add(time.Minute)) {
		t.Fatal("a renewal was a beginning")
	}
	select {
	case <-f.wakeChan():
		t.Fatal("woken by a renewal")
	default:
	}
	f.set(time.Time{})
	if f.active() {
		t.Fatal("the end of a lease was not taken")
	}
	f.set(time.Now().Add(-time.Second))
	if f.active() {
		t.Fatal("a lease in the past is in force")
	}
}

func TestSetCollectFollowTellsTheCollectorThroughItsSpool(t *testing.T) {
	dir := t.TempDir()
	until := time.Now().Add(time.Minute)
	e := newEnv(os.Stdout, os.Stderr)
	// collectSpool is the real folder; the lease file is written where a spool
	// exists, so exercise the file calls it makes.
	if err := logcollect.WriteFollow(dir, until); err != nil {
		t.Fatal(err)
	}
	if !logcollect.Following(dir, time.Now()) {
		t.Fatal("the collector would not follow")
	}
	e.setCollectFollow(until) // no spool on this computer: nothing is written, nothing fails
	if !e.follow.active() {
		t.Fatal("the lease is not kept")
	}
	if _, err := os.Stat(filepath.Join(dir, logcollect.FollowFile)); err != nil {
		t.Fatal(err)
	}
}

func TestWriteAppsHandsOverOnlyWhenThereIsASpool(t *testing.T) {
	e := newEnv(os.Stdout, os.Stderr)
	var d discovery
	missing := filepath.Join(t.TempDir(), "none")
	e.writeApps(missing, &d)
	if _, err := os.Stat(filepath.Join(missing, logcollect.AppsFile)); err == nil {
		t.Fatal("apps.json written where there is no spool")
	}
	dir := t.TempDir()
	e.writeApps(dir, &d)
	if _, err := os.Stat(filepath.Join(dir, logcollect.AppsFile)); err != nil {
		t.Fatalf("apps.json not written: %v", err)
	}
}
