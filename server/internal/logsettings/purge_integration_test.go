//go:build integration

package logsettings_test

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logsettings"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/logstore/logstoretest"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type purgeFx struct {
	t     *testing.T
	ctx   context.Context
	main  *database.DB
	store *logstore.Store
	svc   *logsettings.Service
	seq   int64
}

func newPurgeFx(t *testing.T) *purgeFx {
	t.Helper()
	inst := testdb.New(t)
	logs, _ := logstoretest.New(t)
	return &purgeFx{t: t, ctx: context.Background(), main: inst.DB, store: logstore.New(logs, logstoretest.Quiet),
		svc: logsettings.New(inst.DB, audit.New(inst.DB, nil))}
}

func (f *purgeFx) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.main.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *purgeFx) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.main.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *purgeFx) count(q string, args ...any) (n int) {
	f.t.Helper()
	if err := f.main.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, q, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

// logsOf stores one block for a device that need not exist in the main database.
func (f *purgeFx) logsOf(org, site uuid.UUID) {
	f.t.Helper()
	f.seq++
	b, err := logblock.Seal("linux.journal", logblock.ClassFor("linux.journal"),
		[]logblock.Event{{Time: time.Now().Add(-time.Minute), Level: "info", Message: "hello"}})
	if err != nil {
		f.t.Fatal(err)
	}
	blk := agentproto.CollectedBlock{Seq: 1, Source: "linux.journal", Class: b.Class, Start: b.Start, End: b.End, Count: b.Count, Raw: b.Raw, Codec: b.Codec, Data: b.Data}
	if _, err := f.store.Ingest(f.ctx, logstore.Device{ID: uuid.New(), Organization: org, Site: site}, agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{blk}}); err != nil {
		f.t.Fatal(err)
	}
}

func (f *purgeFx) blocksOf(org uuid.UUID) int {
	f.t.Helper()
	used, err := f.store.Usage(f.ctx)
	if err != nil {
		f.t.Fatal(err)
	}
	for _, u := range used {
		if u.Organization == org {
			return int(u.Blocks)
		}
	}
	return 0
}

func TestTheLogsOfADeletedSiteAndOrganizationArePurgedAfterAWhile(t *testing.T) {
	f := newPurgeFx(t)
	acme := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	hq := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	branch := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, acme)
	f.logsOf(acme, hq)
	f.logsOf(acme, branch)
	f.logsOf(acme, branch)

	// Deleting a site records it, in the deleting transaction.
	f.exec(`DELETE FROM sites WHERE id = $1`, branch)
	if n := f.count(`SELECT count(*) FROM log_purges WHERE scope_kind = 'site' AND scope_id = $1`, branch); n != 1 {
		t.Fatalf("recorded %d times", n)
	}
	// Not yet: the transactions that were storing logs for it may still be open.
	if err := f.svc.PurgeDue(f.ctx, f.store); err != nil {
		t.Fatal(err)
	}
	if f.blocksOf(acme) != 3 {
		t.Fatal("purged at once")
	}
	f.exec(`UPDATE log_purges SET requested_at = now() - interval '11 minutes'`)
	if err := f.svc.PurgeDue(f.ctx, f.store); err != nil {
		t.Fatal(err)
	}
	if got := f.blocksOf(acme); got != 1 {
		t.Fatalf("%d blocks left, want the headquarters' one", got)
	}
	if f.count(`SELECT count(*) FROM log_purges`) != 0 || f.count(`SELECT count(*) FROM audit_log WHERE action = 'logs.purged' AND details->>'blocks' = '2'`) != 1 {
		t.Fatal("the purge was not recorded as done and audited with its counts")
	}

	// Deleting the organization takes the rest, and its audit row stays.
	f.exec(`DELETE FROM sites WHERE id = $1`, hq)
	f.exec(`DELETE FROM organizations WHERE id = $1`, acme)
	f.exec(`UPDATE log_purges SET requested_at = now() - interval '11 minutes'`)
	if err := f.svc.PurgeDue(f.ctx, f.store); err != nil {
		t.Fatal(err)
	}
	if f.blocksOf(acme) != 0 || f.count(`SELECT count(*) FROM log_purges`) != 0 {
		t.Fatal("the organization's logs stayed")
	}
}

func TestOrphanedLogsAreShownAndPurgedOnlyByARequest(t *testing.T) {
	f := newPurgeFx(t)
	known := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.logsOf(known, uuid.New())
	gone, goneSite := uuid.New(), uuid.New()
	f.logsOf(gone, goneSite)

	usage, err := f.svc.Usage(f.ctx, f.store)
	if err != nil {
		t.Fatal(err)
	}
	orphans := 0
	for _, u := range usage {
		if u.Orphaned {
			orphans++
			if u.Organization != gone || u.Blocks != 1 {
				t.Fatalf("%+v", u)
			}
		}
	}
	if orphans != 1 {
		t.Fatalf("%d orphaned organizations", orphans)
	}
	// Nothing deletes them by itself: not the worker, not time.
	if err := f.svc.PurgeDue(f.ctx, f.store); err != nil {
		t.Fatal(err)
	}
	if f.blocksOf(gone) != 1 {
		t.Fatal("orphaned logs were deleted by the worker")
	}
	// An organization the main database has is not orphaned.
	if _, err := f.svc.PurgeOrphaned(f.ctx, f.store, audit.Actor{Type: audit.ActorSystem, Label: "test"}, known); err == nil {
		t.Fatal("the logs of an existing organization were purged as orphaned")
	}
	res, err := f.svc.PurgeOrphaned(f.ctx, f.store, audit.Actor{Type: audit.ActorSystem, Label: "test"}, gone)
	if err != nil || res.Blocks != 1 || f.blocksOf(gone) != 0 || f.blocksOf(known) != 1 {
		t.Fatalf("%+v %v", res, err)
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'logs.purged' AND details->>'orphaned' = 'true'`) != 1 {
		t.Fatal("the purge was not audited")
	}
}
