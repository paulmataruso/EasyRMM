//go:build integration

package sso_test

import (
	"context"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// A SAML sign-in that completes confirms the console name it started at.
func TestSAMLSignInConfirmsTheName(t *testing.T) {
	e := newEnv(t)
	i := newIDP(t, e)
	e.user("sam@sso.test")
	p := e.samlProvider(i, nil)
	if _, err := e.samlSignIn(i, p.ID, samlSession("sam@sso.test"), nil); err != nil {
		t.Fatal(err)
	}
	var n int
	if err := e.db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `SELECT count(*) FROM saml_confirmed_names WHERE provider_id = $1 AND via = 'sign_in'`, p.ID).Scan(&n)
	}); err != nil || n != 1 {
		t.Fatalf("confirmed names after a sign-in: %d, %v", n, err)
	}
}
