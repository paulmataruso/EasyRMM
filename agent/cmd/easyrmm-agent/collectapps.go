package main

import (
	"os"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"github.com/paulmataruso/easyrmm/agent/logcollect"
)

// followLease is the live view of the device's collected logs (ADR-0060
// amendment): the server says until when someone watches, with the agent's
// other log instructions. While it lasts the collector reads, and the uploader
// sends, every two seconds.
type followLease struct {
	until atomic.Int64 // Unix nanoseconds; 0 for none
	once  sync.Once
	wake  chan struct{}
}

func (f *followLease) wakeChan() <-chan struct{} {
	f.once.Do(func() { f.wake = make(chan struct{}, 1) })
	return f.wake
}

// active says whether the lease is in force.
func (f *followLease) active() bool {
	n := f.until.Load()
	return n != 0 && time.Now().UnixNano() < n
}

// set takes the server's word and says whether a lease just began.
func (f *followLease) set(until time.Time) (began bool) {
	was := f.active()
	if until.IsZero() {
		f.until.Store(0)
		return false
	}
	f.until.Store(until.UnixNano())
	if !was && f.active() {
		f.wakeChan()
		select {
		case f.wake <- struct{}{}:
		default:
		}
		return true
	}
	return false
}

// setCollectFollow is the shipper's hook: it records the lease and tells the
// collector through its spool, where there is one.
func (e *env) setCollectFollow(until time.Time) {
	e.follow.set(until)
	dir := collectSpool()
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return
	}
	if err := logcollect.WriteFollow(dir, until); err != nil {
		e.log.Warn("the collector could not be told that someone watches the logs", "error", err)
	}
}

// discovery looks for the catalog's applications, once a minute on Linux and
// every ten minutes on Windows, where each channel is a program to run.
type discovery struct {
	last time.Time
}

// writeApps hands what is installed to the collector through its spool.
func (e *env) writeApps(dir string, d *discovery) {
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return
	}
	every := time.Minute
	if runtime.GOOS == "windows" {
		every = 10 * time.Minute
	}
	if time.Since(d.last) < every {
		return
	}
	d.last = time.Now()
	found := logcollect.Discover(runtime.GOOS, time.Now())
	if wrote, err := logcollect.WriteApps(dir, found); err != nil {
		e.log.Warn("the applications found could not be handed to the collector", "error", err)
	} else if wrote {
		e.log.Info("the log collector found applications to read", "count", len(found.Found))
	}
	e.grantAppLogs(found)
}
