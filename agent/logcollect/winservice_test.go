package logcollect

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/winevents"
)

func TestOpenLogAppendsAndKeepsTwoFilesOfALimit(t *testing.T) {
	dir := t.TempDir()
	f, err := OpenLog(dir)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString("first\n")
	_ = f.Close()
	f, err = OpenLog(dir)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString("second\n")
	_ = f.Close()
	b, _ := os.ReadFile(filepath.Join(dir, LogFile))
	if string(b) != "first\nsecond\n" {
		t.Errorf("log: %q", b)
	}
	// Over the limit, the log moves aside, replacing the one before.
	if err := os.WriteFile(filepath.Join(dir, LogFile), []byte(strings.Repeat("x", logLimit)), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, LogFile+".1"), []byte("old"), 0o600); err != nil {
		t.Fatal(err)
	}
	f, err = OpenLog(dir)
	if err != nil {
		t.Fatal(err)
	}
	_ = f.Close()
	if fi, _ := os.Stat(filepath.Join(dir, LogFile)); fi.Size() != 0 {
		t.Errorf("new log has %d bytes", fi.Size())
	}
	if fi, _ := os.Stat(filepath.Join(dir, LogFile+".1")); fi.Size() != logLimit {
		t.Errorf("moved log has %d bytes", fi.Size())
	}
	if _, err := OpenLog(filepath.Join(dir, "missing", "deeper")); err == nil {
		t.Error("a log in a folder that is not there")
	}
}

// chanSource is a channel with numbered events, read the way ChannelSource
// reads: after a record, and with the newest record named when nothing is
// after it.
type chanSource struct {
	first, last int64
}

func (c *chanSource) Read(_ context.Context, q winevents.Query) (winevents.Result, error) {
	var res winevents.Result
	for r := max(q.After+1, c.first); r <= c.last && len(res.Events) < q.Limit; r++ {
		res.Events = append(res.Events, fmt.Sprintf(`<Event><System><Provider Name="p"/><EventID>7</EventID><Level>4</Level>`+
			`<TimeCreated SystemTime="2026-12-01T10:00:00.000000000Z"/><EventRecordID>%d</EventRecordID><Computer>pc</Computer></System></Event>`, r))
	}
	if len(res.Events) == 0 && q.After > 0 {
		res.Newest = c.last
	}
	return res, nil
}

func TestWindowsChannelResumesAfterItsBookmarkWithoutRepeatsOrLoss(t *testing.T) {
	src := &chanSource{first: 1, last: 5}
	w := &WindowsChannel{Channel: Channel{Name: "Security", Source: "windows.security"}, Src: src}
	ctx := context.Background()
	evs, cur, err := w.Read(ctx, "", time.Time{}, 100)
	if err != nil || len(evs) != 5 || cur != "5" {
		t.Fatalf("first read: %d events, cursor %q, %v", len(evs), cur, err)
	}
	// A restart carries the cursor: nothing is read twice.
	evs, cur2, _ := w.Read(ctx, cur, time.Time{}, 100)
	if len(evs) != 0 || cur2 != "5" {
		t.Fatalf("after a restart: %d events, cursor %q", len(evs), cur2)
	}
	// Events written while it was down are all read, in order, none twice.
	src.last = 9
	evs, cur3, _ := w.Read(ctx, cur2, time.Time{}, 100)
	if len(evs) != 4 || cur3 != "9" || evs[0].Fields["record"] != "6" || evs[3].Fields["record"] != "9" {
		t.Fatalf("catching up: %d events, cursor %q", len(evs), cur3)
	}
}

func TestWindowsChannelNoticesAClearedLogNumberedFromTheStart(t *testing.T) {
	src := &chanSource{first: 1, last: 3}
	w := &WindowsChannel{Channel: Channel{Name: "Security", Source: "windows.security"}, Src: src}
	ctx := context.Background()
	// The bookmark is at 500, and the log now ends at 3: it was cleared.
	evs, cur, err := w.Read(ctx, "500", time.Time{}, 100)
	if err != nil || len(evs) != 0 || cur != "0" {
		t.Fatalf("a cleared log: %d events, cursor %q, %v", len(evs), cur, err)
	}
	evs, cur, _ = w.Read(ctx, cur, time.Time{}, 100)
	if len(evs) != 3 || cur != "3" {
		t.Fatalf("after the reset: %d events, cursor %q", len(evs), cur)
	}
}
