//go:build integration

package sso_test

import (
	"context"
	"net/url"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/sso"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// A SAML provider takes a console name's assertion consumer URL only once a
// sign-in completed there, like an OpenID Connect redirect URI (ADR-0061).
func TestSAMLProvidersAcceptNamesOneByOne(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	pub, _ := url.Parse("https://old.example.net")
	svc := sso.New(db, nil, nil, nil, pub)
	const oldName, newName = "https://old.example.net", "https://rmm.example.com"
	primary := oldName
	svc.SetPrimary(func() string { return primary })

	var id uuid.UUID
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `INSERT INTO saml_providers (name, entity_id, sso_url, certificate, allowed_domains, enabled)
			VALUES ('Okta', 'https://idp.test/m', 'https://idp.test/sso', 'x', ARRAY['example.com'], true) RETURNING id`).Scan(&id)
	}); err != nil {
		t.Fatal(err)
	}

	// Each name has its own entity ID and assertion consumer URL.
	if got := svc.SAMLEntityIDAt(newName); got != newName+sso.SAMLMetadataPath {
		t.Errorf("entity ID at the new name: %s", got)
	}
	if svc.SAMLACSURL() != oldName+sso.SAMLACSPath {
		t.Errorf("the primary's ACS URL: %s", svc.SAMLACSURL())
	}

	// No confirmed name: the primary only.
	if ok, _ := svc.SAMLAllowed(ctx, id, oldName); !ok {
		t.Error("a new provider cannot start at the primary")
	}
	if ok, _ := svc.SAMLAllowed(ctx, id, newName); ok {
		t.Error("a new provider starts at a name nobody confirmed")
	}
	// Seeding confirms the name it was registered for, once.
	if err := svc.SeedConfirmed(ctx, oldName); err != nil {
		t.Fatal(err)
	}
	if err := svc.SeedConfirmed(ctx, "https://other.example.net"); err != nil {
		t.Fatal(err)
	}
	if ok, _ := svc.SAMLAllowed(ctx, id, "https://other.example.net"); ok {
		t.Error("seeding confirmed a second name")
	}

	// The move makes the new name the primary; the provider still takes the old
	// name only, so a browser at the new name is sent there. Step 4 waits.
	primary = newName
	if at, _ := svc.SAMLStartAt(ctx, id, newName); at != oldName {
		t.Errorf("start at %q before the new name is confirmed", at)
	}
	if names, _ := svc.UnconfirmedAt(ctx, newName); len(names) != 1 || names[0] != "Okta" {
		t.Errorf("step 4 does not wait for the SAML provider: %v", names)
	}
	st, err := svc.SAMLNames(ctx, []string{oldName, newName})
	if err != nil || len(st[id]) != 2 || !st[id][0].Confirmed || st[id][1].Confirmed || st[id][1].ACSURL != newName+sso.SAMLACSPath {
		t.Fatalf("names: %+v, %v", st[id], err)
	}

	// A completed sign-in at the new name confirms it.
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO saml_confirmed_names (provider_id, origin, via) VALUES ($1, $2, 'sign_in')`, id, newName)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if at, _ := svc.SAMLStartAt(ctx, id, newName); at != newName {
		t.Errorf("start at %q after confirming", at)
	}
	if names, _ := svc.UnconfirmedAt(ctx, newName); len(names) != 0 {
		t.Errorf("still unconfirmed: %v", names)
	}
}
