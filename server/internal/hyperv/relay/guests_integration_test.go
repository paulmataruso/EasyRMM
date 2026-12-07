//go:build integration

package relay

import (
	"context"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// SQLGuests reads WP-G's hyperv_guests. That table is not on this branch, so the test makes a stand-in of the shape the
// plan gives it (host_device_id, vm_id, guest_device_id, link_state); only a link a person accepted counts.
func TestSQLGuests(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	super, err := pgx.Connect(ctx, inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	defer super.Close(ctx)
	for _, q := range []string{
		`CREATE TABLE hyperv_guests (host_device_id uuid, vm_id text, guest_device_id uuid, link_state text)`,
		`GRANT SELECT ON hyperv_guests TO easyrmm_app`,
	} {
		if _, err := super.Exec(ctx, q); err != nil {
			t.Fatal(err)
		}
	}
	host, guest := uuid.New(), uuid.New()
	for vm, state := range map[string]string{"11111111-1111-4111-8111-111111111111": "linked", "22222222-2222-4222-8222-222222222222": "proposed"} {
		if _, err := super.Exec(ctx, `INSERT INTO hyperv_guests VALUES ($1, upper($2), $3, $4)`, host, vm, guest, state); err != nil {
			t.Fatal(err)
		}
	}
	g := SQLGuests{DB: inst.DB}
	if got, ok, err := g.LinkedGuest(ctx, host, "11111111-1111-4111-8111-111111111111"); err != nil || !ok || got != guest {
		t.Errorf("linked: %v %v %v", got, ok, err)
	}
	if _, ok, err := g.LinkedGuest(ctx, host, "22222222-2222-4222-8222-222222222222"); err != nil || ok {
		t.Errorf("a proposal is not a link: %v %v", ok, err)
	}
	if _, ok, err := g.LinkedGuest(ctx, uuid.New(), "11111111-1111-4111-8111-111111111111"); err != nil || ok {
		t.Errorf("another host: %v %v", ok, err)
	}
	if _, _, err := (SQLGuests{DB: inst.DB}).LinkedGuest(ctx, host, "x"); err != nil {
		t.Errorf("an unknown VM: %v", err)
	}
}
