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

// One redirect URI per console name (ADR-0061, slice 6): a sign-in starts at a
// name only when the provider has accepted it, and the primary until then.
func TestProvidersAcceptNamesOneByOne(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	pub, _ := url.Parse("https://old.example.net")
	svc := sso.New(db, nil, nil, nil, pub)
	const oldName, newName = "https://old.example.net", "https://rmm.example.com"
	primary := oldName
	svc.SetPrimary(func() string { return primary })

	provider := func(name string, enabled bool) uuid.UUID {
		t.Helper()
		var id uuid.UUID
		err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `INSERT INTO identity_providers (name, issuer, client_id, client_secret_sealed, allowed_domains, enabled)
				VALUES ($1, 'https://login.example.test', 'c', 's', ARRAY['example.com'], $2) RETURNING id`, name, enabled).Scan(&id)
		})
		if err != nil {
			t.Fatal(err)
		}
		return id
	}
	a, b := provider("Entra", true), provider("Off", false)

	// A provider with no confirmed name starts at the primary, and nowhere else.
	if ok, _ := svc.Allowed(ctx, a, oldName); !ok {
		t.Error("a new provider cannot start at the primary")
	}
	if ok, _ := svc.Allowed(ctx, a, newName); ok {
		t.Error("a new provider starts at a name nobody confirmed")
	}
	// Providers set up before names could move keep the name they were
	// registered for; seeding does not touch one that has a confirmed name.
	if err := svc.SeedConfirmed(ctx, oldName); err != nil {
		t.Fatal(err)
	}
	if err := svc.SeedConfirmed(ctx, "https://other.example.net"); err != nil {
		t.Fatal(err)
	}
	if ok, _ := svc.Allowed(ctx, a, "https://other.example.net"); ok {
		t.Error("seeding confirmed a second name")
	}

	// The deployment moves: the new name is the primary but is not confirmed.
	primary = newName
	if ok, _ := svc.Allowed(ctx, a, newName); ok {
		t.Error("the new primary is accepted before a sign-in there")
	}
	// A browser at the new name is sent to a name that works.
	if at, err := svc.StartAt(ctx, a, newName); err != nil || at != oldName {
		t.Errorf("start at %q (%v), want the old name", at, err)
	}
	if at, _ := svc.StartAt(ctx, a, oldName); at != oldName {
		t.Errorf("the confirmed name moved to %q", at)
	}
	if names, _ := svc.UnconfirmedAt(ctx, newName); len(names) != 1 || names[0] != "Entra" {
		t.Errorf("unconfirmed at the new name: %v (a disabled provider does not count)", names)
	}

	// The page shows the exact URI to register and what is confirmed.
	st, err := svc.Names(ctx, []string{oldName, newName})
	if err != nil {
		t.Fatal(err)
	}
	got := st[a]
	if len(got) != 2 || !got[0].Confirmed || got[1].Confirmed || got[1].RedirectURI != newName+"/api/v1/auth/sso/callback" {
		t.Errorf("names for the provider: %+v", got)
	}
	if len(st[b]) != 2 {
		t.Errorf("a disabled provider's names: %+v", st[b])
	}

	// A completed sign-in confirms the name (the callback does this through
	// the unexported confirm; the flow is covered with Dex).
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO sso_confirmed_names (provider_id, origin, via) VALUES ($1, $2, 'sign_in')`, a, newName)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if ok, _ := svc.Allowed(ctx, a, newName); !ok {
		t.Error("a confirmed name is not accepted")
	}
	if at, _ := svc.StartAt(ctx, a, newName); at != newName {
		t.Errorf("start at %q after confirming", at)
	}
	if names, _ := svc.UnconfirmedAt(ctx, newName); len(names) != 0 {
		t.Errorf("still unconfirmed: %v", names)
	}
}

// A name the server writes for the deployment's own provider (Authentik) is
// confirmed without a sign-in, since authentik-setup registers its redirect URI
// (ADR-0061): ConfirmDeployment does nothing while the provider does not exist,
// confirms each name once for it, and touches no other provider.
func TestConfirmDeploymentConfirmsNamesOfTheManagedProvider(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	pub, _ := url.Parse("https://old.example.net")
	svc := sso.New(db, nil, nil, nil, pub)
	const oldName, newName = "https://old.example.net", "https://rmm.example.com"
	svc.SetPrimary(func() string { return oldName })
	count := func(provider uuid.UUID) (n int) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT count(*) FROM sso_confirmed_names WHERE provider_id = $1`, provider).Scan(&n)
		}); err != nil {
			t.Fatal(err)
		}
		return n
	}

	// Without the managed provider there is nothing to confirm, and no error.
	if err := svc.ConfirmDeployment(ctx, newName); err != nil {
		t.Fatalf("without the provider: %v", err)
	}
	if count(sso.DeploymentProviderID) != 0 {
		t.Fatal("a name was confirmed for a provider that does not exist")
	}

	var other uuid.UUID
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO identity_providers (id, name, issuer, client_id, client_secret_sealed, allowed_domains, enabled)
			VALUES ($1, 'Authentik', 'https://login.example.test', 'c', 's', ARRAY['example.com'], true)`, sso.DeploymentProviderID); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `INSERT INTO identity_providers (name, issuer, client_id, client_secret_sealed, allowed_domains, enabled)
			VALUES ('Entra', 'https://login.example.test', 'c', 's', ARRAY['example.com'], true) RETURNING id`).Scan(&other)
	}); err != nil {
		t.Fatal(err)
	}

	for range 2 { // the second call changes nothing
		if err := svc.ConfirmDeployment(ctx, newName); err != nil {
			t.Fatal(err)
		}
	}
	if count(sso.DeploymentProviderID) != 1 {
		t.Fatalf("%d confirmed names, want 1", count(sso.DeploymentProviderID))
	}
	if ok, _ := svc.Allowed(ctx, sso.DeploymentProviderID, newName); !ok {
		t.Error("the managed provider does not take the new name")
	}
	if count(other) != 0 {
		t.Error("another provider got the name")
	}
	if ok, _ := svc.Allowed(ctx, other, newName); ok {
		t.Error("another provider starts at the name")
	}
	if err := svc.ConfirmDeployment(ctx, oldName); err != nil {
		t.Fatal(err)
	}
	if count(sso.DeploymentProviderID) != 2 {
		t.Fatalf("%d confirmed names, want 2", count(sso.DeploymentProviderID))
	}
}
