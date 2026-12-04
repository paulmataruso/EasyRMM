//go:build integration

package logsettings_test

import (
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// A device's purge of one organization's logs is carried out when due, and
// deletes only that organization's blocks of that device (ADR-0060).
func TestADeviceMovedAwayHasItsEarlierLogsPurgedWhenDue(t *testing.T) {
	f := newPurgeFx(t)
	acme := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	hq, main := uuid.New(), uuid.New()
	dev := uuid.New()

	store := func(org, site uuid.UUID, seq int64) {
		t.Helper()
		b, err := logblock.Seal("linux.journal", logblock.ClassFor("linux.journal"),
			[]logblock.Event{{Time: time.Now().Add(-time.Minute), Level: "info", Message: "hello"}})
		if err != nil {
			t.Fatal(err)
		}
		blk := agentproto.CollectedBlock{Seq: seq, Source: "linux.journal", Class: b.Class, Start: b.Start, End: b.End, Count: b.Count, Raw: b.Raw, Codec: b.Codec, Data: b.Data}
		if _, err := f.store.Ingest(f.ctx, logstore.Device{ID: dev, Organization: org, Site: site}, agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{blk}}); err != nil {
			t.Fatal(err)
		}
	}
	store(acme, hq, 1)
	store(acme, hq, 2)
	store(globex, main, 3)

	f.exec(`INSERT INTO log_device_purges (device_id, organization_id, device_name, organization_name, due_at) VALUES ($1, $2, 'srv', 'Acme', now() + interval '1 day')`, dev, acme)
	if err := f.svc.PurgeDue(f.ctx, f.store); err != nil {
		t.Fatal(err)
	}
	if f.blocksOf(acme) != 2 {
		t.Fatal("purged before it was due")
	}
	f.exec(`UPDATE log_device_purges SET due_at = now() - interval '1 minute'`)
	if err := f.svc.PurgeDue(f.ctx, f.store); err != nil {
		t.Fatal(err)
	}
	if f.blocksOf(acme) != 0 {
		t.Fatalf("%d of Acme's blocks stayed", f.blocksOf(acme))
	}
	if f.blocksOf(globex) != 1 {
		t.Fatal("the logs of the organization the device is in now were deleted")
	}
	if f.count(`SELECT count(*) FROM log_device_purges`) != 0 ||
		f.count(`SELECT count(*) FROM audit_log WHERE action = 'logs.purged' AND details->>'blocks' = '2' AND details->>'moved' = 'true'`) != 1 {
		t.Fatal("the purge was not removed and audited with its counts")
	}
}
