//go:build integration

package app

import (
	"crypto/ed25519"
	"crypto/rand"
	"io"
	"log/slog"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The channel signs each frame with the key its device is signed for, looked
// up from the ring as the server runs (ADR-0057, ADR-0059): after a rotation a
// device that was given the old key is still signed for with it, and one given
// the new key with the new one. A frame is never signed with the key the
// server started with just because it started with it.
func TestChannelFramesFollowTheRing(t *testing.T) {
	inst := testdb.New(t)
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	ring, err := jobkeys.Open(t.Context(), inst.DB, sealer, log, jobkeys.Options{Version: "1.0.0", Audit: audit.New(inst.DB, nil)})
	if err != nil {
		t.Fatal(err)
	}
	first := ring.Newest()
	lookup := channelKey(inst.DB, ring)

	var org, site uuid.UUID
	if err := inst.DB.InTx(t.Context(), database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(t.Context(), `INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		return tx.QueryRow(t.Context(), `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site)
	}); err != nil {
		t.Fatal(err)
	}
	device := func(name string, given *int64) uuid.UUID {
		t.Helper()
		pub, _, _ := ed25519.GenerateKey(rand.Reader)
		var id uuid.UUID
		if err := inst.DB.InTx(t.Context(), database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(t.Context(), `INSERT INTO devices (organization_id, site_id, name, hostname, os_description, platform, agent_public_key, enrolled_at, job_key_given_generation)
				VALUES ($1, $2, $3, $3, 'Linux', 'linux', $4, now(), $5) RETURNING id`, org, site, name, []byte(pub), given).Scan(&id)
		}); err != nil {
			t.Fatal(err)
		}
		return id
	}
	oldDev := device("enrolled-before", nil)

	if k, err := lookup(t.Context(), oldDev); err != nil || !k.Equal(first.Private) {
		t.Fatalf("before the rotation: %v", err)
	}
	if _, err := ring.Start(t.Context(), jobkeys.ReasonPlanned, jobkeys.HostBy()); err != nil {
		t.Fatal(err)
	}
	second := ring.Newest()
	if second.Generation == first.Generation {
		t.Fatal("no new key")
	}
	if k, err := lookup(t.Context(), oldDev); err != nil || !k.Equal(first.Private) {
		t.Errorf("a device given the old key must still be signed for with it: %v", err)
	}
	gen := second.Generation
	newDev := device("enrolled-after", &gen)
	if k, err := lookup(t.Context(), newDev); err != nil || !k.Equal(second.Private) {
		t.Errorf("a device given the new key must be signed for with it: %v", err)
	}
}
