//go:build integration

package jobs

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// TestMaskedSecretTypedForAChangeIsNeverKeptInClear: the secret a person
// types for a masked value goes into the masked store behind a reference when
// the change is created; the input, the records, the results, the API
// answers and the logs never hold it; the signed payload of the delivery does.
func TestMaskedSecretTypedForAChangeIsNeverKeptInClear(t *testing.T) {
	var logs bytes.Buffer
	prev := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug})))
	defer slog.SetDefault(prev)

	r := writeFixture(t)
	app := []string{"SOFTWARE", "Vendor", "App"}
	const marker = "typed-secret-marker-77"
	typed := b64s(utf16z(marker))
	items := []RegistryItemIn{
		dwordItem(app, "Level", 5),
		{Action: agentproto.ActSetValue, Path: app, Name: sPtr("ApiToken"), Type: 1, Value: &RegistryValueIn{Text: sPtr(marker)}},
	}
	run, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: items})
	if err != nil {
		t.Fatal(err)
	}

	// The stored input holds a reference to the masked store, not the data.
	stored := r.ownerStr(`SELECT input::text FROM job_inputs WHERE job_id = $1`, run.JobID)
	if strings.Contains(stored, typed) || strings.Contains(stored, marker) {
		t.Fatalf("the stored input holds the secret: %s", stored)
	}
	if !strings.Contains(stored, `"dataRef"`) {
		t.Fatalf("the stored input has no reference: %s", stored)
	}
	if n := r.ownerStr(`SELECT count(*)::text FROM registry_masked_values WHERE job_id = $1 AND run_id = $2 AND value_name = 'ApiToken' AND data = decode($3, 'base64')`, run.JobID, run.RunID, typed); n != "1" {
		t.Fatalf("the secret is in the masked store %s times, want once", n)
	}

	// The delivery signs the data.
	got := r.deliver()
	if len(got) != 1 {
		t.Fatalf("%d payloads", len(got))
	}
	inp, err := agentproto.DecodeRegistryInput(got[0].Input)
	if err != nil {
		t.Fatal(err)
	}
	if inp.Items[1].Data != typed || inp.Items[1].DataRef != "" {
		t.Fatalf("the signed input does not carry the data: %+v", inp.Items[1])
	}

	// The agent answers, as a careless one that echoes the new data back.
	backups := []agentproto.RegBackup{
		{I: 0, Action: "set_value", Path: app, Name: sPtr("Level"), Existed: true, Type: 4, Size: 4, Data: b64s(dwordBytes(1))},
		{I: 1, Action: "set_value", Path: app, Name: sPtr("ApiToken"), Existed: true, Type: 1, Size: 6, Data: b64s(utf16z("old"))},
	}
	outcomes := []agentproto.RegOutcome{
		{I: 0, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 4, Size: 4, Data: b64s(dwordBytes(5)), SHA256: agentproto.DataSHA256(dwordBytes(5))}},
		{I: 1, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 1, Size: 46, Data: typed}},
	}
	r.answer(run.RunID, agentproto.RunSucceeded, changeLines(inp, backups, outcomes), nil)

	// Nowhere in the database but the masked store, whatever the table.
	c, err := pgx.Connect(r.ctx, r.super)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = c.Close(r.ctx) }()
	rows, err := c.Query(r.ctx, `SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' AND table_name <> 'registry_masked_values'`)
	if err != nil {
		t.Fatal(err)
	}
	var tables []string
	for rows.Next() {
		var n string
		if err := rows.Scan(&n); err != nil {
			t.Fatal(err)
		}
		tables = append(tables, n)
	}
	rows.Close()
	for _, tb := range tables {
		var n int
		q := `SELECT count(*) FROM public.` + pgx.Identifier{tb}.Sanitize() + ` x WHERE x::text LIKE '%' || $1 || '%' OR x::text LIKE '%' || $2 || '%'`
		if err := c.QueryRow(r.ctx, q, typed, marker).Scan(&n); err != nil {
			t.Fatal(err)
		}
		if n != 0 {
			t.Errorf("the secret is in %d rows of %s", n, tb)
		}
	}

	// Nor in what the API answers.
	job, err := r.svc.GetJob(r.ctx, r.tech, run.JobID)
	if err != nil {
		t.Fatal(err)
	}
	view, err := r.svc.ReadRegistryResult(r.ctx, r.tech, run.RunID)
	if err != nil {
		t.Fatal(err)
	}
	list, err := r.svc.ListRegistryChanges(r.ctx, r.tech, r.pc, 50)
	if err != nil {
		t.Fatal(err)
	}
	for name, v := range map[string]any{"job": job, "result": view, "changes": list} {
		b, _ := json.Marshal(v)
		if strings.Contains(string(b), typed) || strings.Contains(string(b), marker) {
			t.Errorf("the %s answer holds the secret: %s", name, b)
		}
	}
	if strings.Contains(logs.String(), typed) || strings.Contains(logs.String(), marker) {
		t.Errorf("the log holds the secret: %s", logs.String())
	}

	// The store's function takes data only for a change created in its own
	// transaction: not for this one, which is committed.
	if _, err := c.Exec(r.ctx, `SELECT easyrmm_registry_masked_put($1, '[]'::jsonb)`, run.JobID); err == nil {
		t.Error("the masked store took data for a change from an earlier transaction")
	}

	// An undo still has what it needs: the old data, by reference.
	if n := r.ownerStr(`SELECT count(*)::text FROM registry_masked_values WHERE job_id = $1`, run.JobID); n != "2" {
		t.Errorf("%s values kept for the change: the typed one and the old one, want 2", n)
	}
}
