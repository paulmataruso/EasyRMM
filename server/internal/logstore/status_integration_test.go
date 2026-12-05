//go:build integration

package logstore_test

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// How logging stands on a device (ADR-0060, Status): a request with only a
// status is taken, bounded, and the last one is kept.
func TestStatusIsKeptBoundedAndTheLastOneStays(t *testing.T) {
	f := newFx(t)
	none, err := f.store.Status(f.ctx, database.System, f.dev)
	if err != nil || none.Reported != nil || none.Configure != nil || none.File != nil {
		t.Fatalf("a device that sent none: %+v %v", none, err)
	}
	now := time.Now().UTC()
	f.ingest(f.device1(), agentproto.CollectedBatch{Status: &agentproto.CollectedStatus{
		Configure: &agentproto.ConfigureStatus{Mode: agentproto.ConfigureConfigured, At: now, Items: []agentproto.ConfigureItem{
			{ID: "audit.logon", Status: "set"},
			{ID: "audit.process", Status: "managed elsewhere", Detail: strings.Repeat("é", 400)},
			{ID: "", Status: "set"},
		}},
		File: &agentproto.FileSourceStatus{State: agentproto.FileMissing, Detail: "no file"},
	}})
	got, err := f.store.Status(f.ctx, database.System, f.dev)
	if err != nil || got.Reported == nil || got.Configure == nil || got.File == nil {
		t.Fatalf("%+v %v", got, err)
	}
	if len(got.Configure.Items) != 2 || len(got.Configure.Items[1].Detail) > agentproto.MaxStatusDetail || strings.ContainsRune(got.Configure.Items[1].Detail, '�') {
		t.Fatalf("items %+v", got.Configure.Items)
	}
	if got.File.State != agentproto.FileMissing {
		t.Fatalf("file %+v", got.File)
	}

	// A status that says nothing valid is not stored over a good one.
	f.ingest(f.device1(), agentproto.CollectedBatch{Status: &agentproto.CollectedStatus{
		Configure: &agentproto.ConfigureStatus{Mode: "whatever", At: now}, File: &agentproto.FileSourceStatus{State: "bogus"},
	}})
	if again, _ := f.store.Status(f.ctx, database.System, f.dev); again.Configure == nil || again.Configure.Mode != agentproto.ConfigureConfigured {
		t.Fatalf("an invalid status replaced a good one: %+v", again)
	}
	// A new one replaces it.
	f.ingest(f.device1(), agentproto.CollectedBatch{Status: &agentproto.CollectedStatus{
		Configure: &agentproto.ConfigureStatus{Mode: agentproto.ConfigureUndone, At: now},
	}})
	if again, _ := f.store.Status(f.ctx, database.System, f.dev); again.Configure.Mode != agentproto.ConfigureUndone || again.File != nil {
		t.Fatalf("%+v", again)
	}
}

// Why collection that is on collects nothing is kept, bounded, and only for the
// one state the agent says it with.
func TestStatusKeepsWhyCollectionIsUnavailable(t *testing.T) {
	f := newFx(t)
	f.ingest(f.device1(), agentproto.CollectedBatch{Status: &agentproto.CollectedStatus{
		Collection: &agentproto.CollectionStatus{State: agentproto.CollectionUnavailable, Detail: strings.Repeat("é", 400)},
	}})
	got, err := f.store.Status(f.ctx, database.System, f.dev)
	if err != nil || got.Collection == nil || got.Collection.State != agentproto.CollectionUnavailable {
		t.Fatalf("%+v %v", got, err)
	}
	if len(got.Collection.Detail) > agentproto.MaxStatusDetail || strings.ContainsRune(got.Collection.Detail, '\uFFFD') {
		t.Fatalf("detail %q", got.Collection.Detail)
	}
	// A state the server does not know is not stored; a status of nothing else leaves the last one.
	f.ingest(f.device1(), agentproto.CollectedBatch{Status: &agentproto.CollectedStatus{Collection: &agentproto.CollectionStatus{State: "bogus"}}})
	if again, _ := f.store.Status(f.ctx, database.System, f.dev); again.Collection == nil {
		t.Fatal("an invalid status replaced a good one")
	}
	// A report without it clears it: collection runs, or is off.
	f.ingest(f.device1(), agentproto.CollectedBatch{Status: &agentproto.CollectedStatus{Configure: &agentproto.ConfigureStatus{Mode: agentproto.ConfigureUndone, At: time.Now().UTC()}}})
	if again, _ := f.store.Status(f.ctx, database.System, f.dev); again.Collection != nil {
		t.Fatalf("%+v", again.Collection)
	}
}
