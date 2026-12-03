//go:build integration

package assets_test

import (
	"errors"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/assets"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// An asset's notes warn like a page's text: refused once with the numbers of
// the lines that look like a secret, never their text, and saved when the
// person says they saw them; only new or changed lines warn.
func TestAssetNotesWarnAboutSecrets(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	notes := "Rack 2\npassword: hunter2-hunter2\nback of the cage"

	_, err := e.svc.Create(e.ctx, tech, e.acme, assets.Input{SiteID: e.hq, Notes: notes})
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Code != "secret_like_text" || !slices.Equal(ae.Lines, []int{2}) || strings.Contains(ae.Message, "hunter2") {
		t.Fatalf("create: %v", err)
	}
	a, err := e.svc.Create(e.ctx, tech, e.acme, assets.Input{SiteID: e.hq, Notes: notes, AcknowledgeSecrets: true})
	if err != nil {
		t.Fatal(err)
	}
	var logged int
	if err := e.super.QueryRow(e.ctx, `SELECT (details->>'secretLinesAcknowledged')::int FROM audit_log WHERE action = 'asset.create' AND target_id = $1`, a.ID.String()).Scan(&logged); err != nil || logged != 1 {
		t.Fatalf("the audit record says %d lines (%v)", logged, err)
	}
	var all string
	if err := e.super.QueryRow(e.ctx, `SELECT string_agg(details::text, ' ') FROM audit_log WHERE action LIKE 'asset.%'`).Scan(&all); err != nil || strings.Contains(all, "hunter2") {
		t.Fatalf("the audit log holds the secret (%v)", err)
	}

	// The line saved anyway is not raised again; a new one is.
	same := notes + "\nmore about the rack"
	if _, err := e.svc.Update(e.ctx, tech, a.ID, assets.Patch{Notes: &same}); err != nil {
		t.Fatalf("an old line raised again: %v", err)
	}
	worse := same + "\ntoken = abcdef123456"
	_, err = e.svc.Update(e.ctx, tech, a.ID, assets.Patch{Notes: &worse})
	if !errors.As(err, &ae) || ae.Code != "secret_like_text" || !slices.Equal(ae.Lines, []int{5}) {
		t.Fatalf("update: %v", err)
	}
	if _, err := e.svc.Update(e.ctx, tech, a.ID, assets.Patch{Notes: &worse, AcknowledgeSecrets: true}); err != nil {
		t.Fatal(err)
	}
	// Notes with nothing in them that looks like a secret, and an update that
	// leaves notes alone, are not warned about.
	plain := "Rack 2"
	if _, err := e.svc.Update(e.ctx, tech, a.ID, assets.Patch{Notes: &plain}); err != nil {
		t.Fatal(err)
	}
	status := "retired"
	if _, err := e.svc.Update(e.ctx, tech, a.ID, assets.Patch{Status: &status}); err != nil {
		t.Fatal(err)
	}
}
