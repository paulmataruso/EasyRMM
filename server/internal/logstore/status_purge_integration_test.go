//go:build integration

package logstore_test

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The status a device reported goes with its organization's logs, and carries
// the collector's own account: each source's delay, reader gaps and drops.
func TestStatusHoldsTheCollectorsAccountAndGoesWithAPurge(t *testing.T) {
	f := newFx(t)
	now := time.Now().UTC()
	f.ingest(f.device1(), agentproto.CollectedBatch{Status: &agentproto.CollectedStatus{
		Sources: []agentproto.SourceStatus{{Source: "linux.audit", LastEvent: now.Add(-time.Minute), DelaySeconds: 120, Events: 40}, {Source: "Bad Name!", Events: 1}},
		Readers: []agentproto.ReaderStatus{{Reader: "journal", Failures: 3}},
		Dropped: 5,
	}})
	got, err := f.store.Status(f.ctx, database.System, f.dev)
	if err != nil || len(got.Sources) != 1 || got.Sources[0].DelaySeconds != 120 || got.Readers[0].Failures != 3 || got.Dropped != 5 {
		t.Fatalf("%+v %v", got, err)
	}
	if _, _, err := f.store.PurgeScope(f.ctx, "organization", f.acme); err != nil {
		t.Fatal(err)
	}
	if after, _ := f.store.Status(f.ctx, database.System, f.dev); after.Reported != nil || len(after.Sources) != 0 {
		t.Fatalf("the status stayed after its organization's purge: %+v", after)
	}
}
