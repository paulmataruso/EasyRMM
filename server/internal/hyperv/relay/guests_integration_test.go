//go:build integration

package relay

import (
	"context"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// SQLGuests reads the real hyperv_guests table (migration hyperv_guests). Only a link a person accepted counts: a proposal, a
// refusal and an unlinked row are not links.
func TestSQLGuests(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	super, err := pgx.Connect(ctx, inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	defer super.Close(ctx)
	var org, site, host, guest uuid.UUID
	for _, q := range []struct {
		sql  string
		args []any
		to   *uuid.UUID
	}{
		{`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`, nil, &org},
		{`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, []any{&org}, &site},
		{`INSERT INTO devices (organization_id, site_id, name, platform, agent_public_key, enrolled_at) VALUES ($1, $2, 'HV-1', 'windows', decode(repeat('01', 32), 'hex'), now()) RETURNING id`, []any{&org, &site}, &host},
		{`INSERT INTO devices (organization_id, site_id, name, platform, agent_public_key, enrolled_at) VALUES ($1, $2, 'web-01', 'windows', decode(repeat('02', 32), 'hex'), now()) RETURNING id`, []any{&org, &site}, &guest},
	} {
		args := make([]any, len(q.args))
		for i, a := range q.args {
			args[i] = *(a.(*uuid.UUID))
		}
		if err := super.QueryRow(ctx, q.sql, args...).Scan(q.to); err != nil {
			t.Fatal(err)
		}
	}
	const linked, proposed, unlinked = "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222", "33333333-3333-4333-8333-333333333333"
	for vm, state := range map[string]string{linked: "linked", proposed: "proposed", unlinked: "none"} {
		g := &guest
		if state == "none" {
			g = nil
		}
		if _, err := super.Exec(ctx, `INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, guest_device_id, link_state, candidates)
			VALUES ($1, $2, $3, $4, $5, $6, ARRAY[$7]::uuid[])`, host, vm, org, site, g, state, guest); err != nil {
			t.Fatal(err)
		}
	}
	// A linked VM that is linked to a computer which was deleted has no guest, so it is no link.
	g := SQLGuests{DB: inst.DB}
	if got, ok, err := g.LinkedGuest(ctx, host, linked); err != nil || !ok || got != guest {
		t.Errorf("linked: %v %v %v", got, ok, err)
	}
	// The relay may give the VM ID in either case; the table keeps it in lower case.
	if got, ok, err := g.LinkedGuest(ctx, host, strings.ToUpper(linked)); err != nil || !ok || got != guest {
		t.Errorf("upper case: %v %v %v", got, ok, err)
	}
	for _, vm := range []string{proposed, unlinked} {
		if _, ok, err := g.LinkedGuest(ctx, host, vm); err != nil || ok {
			t.Errorf("%s is not a link: %v %v", vm, ok, err)
		}
	}
	if _, ok, err := g.LinkedGuest(ctx, uuid.New(), linked); err != nil || ok {
		t.Errorf("another host: %v %v", ok, err)
	}
	if _, _, err := g.LinkedGuest(ctx, host, "x"); err != nil {
		t.Errorf("an unknown VM: %v", err)
	}
	// The computer is deleted: the row stays and is no link.
	if _, err := super.Exec(ctx, `DELETE FROM devices WHERE id = $1`, guest); err != nil {
		t.Fatal(err)
	}
	if _, ok, err := g.LinkedGuest(ctx, host, linked); err != nil || ok {
		t.Errorf("deleted guest: %v %v", ok, err)
	}
}
