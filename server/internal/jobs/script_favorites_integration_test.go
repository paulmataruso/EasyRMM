//go:build integration

package jobs

import (
	"errors"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A favorite is the person's own: it is listed and flagged for them only,
// can be set only on a script they may read, ends with the script or the
// person, and writes no audit record.
func TestScriptFavorites(t *testing.T) {
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	hqTech := f.user("hqtech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	hqTech2 := f.user("hqtech2@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	globexTech := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.globex})

	shared, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "Disk usage", Shell: "bash", Body: "df -h"})
	if err != nil {
		t.Fatal(err)
	}
	acme, err := f.svc.CreateScript(f.ctx, super, ScriptInput{OrganizationID: &f.acme, Name: "Acme inventory", Shell: "sh", Body: "uname -a"})
	if err != nil {
		t.Fatal(err)
	}
	if shared.Favorite || acme.Favorite {
		t.Fatal("a new script is a favorite")
	}
	audits := f.str(`SELECT count(*)::text FROM audit_log`)

	got, err := f.svc.SetScriptFavorite(f.ctx, hqTech, acme.ID, true)
	if err != nil || !got.Favorite || got.Body != "" {
		t.Fatalf("favouriting: %+v %v", got, err)
	}
	// Doing it twice is the same as once.
	if _, err := f.svc.SetScriptFavorite(f.ctx, hqTech, acme.ID, true); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.SetScriptFavorite(f.ctx, hqTech, shared.ID, true); err != nil {
		t.Fatal(err)
	}
	// Per person: the other technician sees neither flag nor list entry.
	mine, err := f.svc.ListScripts(f.ctx, hqTech, ScriptQuery{Favorites: true})
	if err != nil || len(mine) != 2 || !mine[0].Favorite || !mine[1].Favorite {
		t.Fatalf("my favorites %+v %v", mine, err)
	}
	theirs, err := f.svc.ListScripts(f.ctx, hqTech2, ScriptQuery{Favorites: true})
	if err != nil || len(theirs) != 0 {
		t.Fatalf("someone else's favorites leaked: %+v %v", theirs, err)
	}
	all, err := f.svc.ListScripts(f.ctx, hqTech2, ScriptQuery{})
	if err != nil || len(all) != 2 || all[0].Favorite || all[1].Favorite {
		t.Fatalf("flags leaked: %+v %v", all, err)
	}
	// The detail carries the flag too, and the filter combines with the others.
	if d, err := f.svc.GetScript(f.ctx, hqTech, acme.ID); err != nil || !d.Favorite {
		t.Errorf("detail %+v %v", d, err)
	}
	if d, err := f.svc.GetScript(f.ctx, hqTech2, acme.ID); err != nil || d.Favorite {
		t.Errorf("detail for another person %+v %v", d, err)
	}
	if l, err := f.svc.ListScripts(f.ctx, hqTech, ScriptQuery{Favorites: true, Shared: true}); err != nil || len(l) != 1 || l[0].Name != "Disk usage" {
		t.Errorf("favorite and shared filter %+v %v", l, err)
	}

	// What the person cannot read is not found, for adding and removing.
	for _, fav := range []bool{true, false} {
		if _, err := f.svc.SetScriptFavorite(f.ctx, globexTech, acme.ID, fav); !errors.Is(err, apperr.ErrNotFound) {
			t.Errorf("Globex favorite=%v on Acme's script: %v", fav, err)
		}
	}
	if _, err := f.svc.SetScriptFavorite(f.ctx, hqTech, shared.ID, true); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM script_favorites WHERE user_id = (SELECT id FROM users WHERE email = 'globex@example.com')`); n != "0" {
		t.Errorf("a refused favorite was stored: %s", n)
	}

	// Removing.
	if got, err := f.svc.SetScriptFavorite(f.ctx, hqTech, acme.ID, false); err != nil || got.Favorite {
		t.Fatalf("removing: %+v %v", got, err)
	}
	if mine, _ := f.svc.ListScripts(f.ctx, hqTech, ScriptQuery{Favorites: true}); len(mine) != 1 {
		t.Errorf("after removing: %d", len(mine))
	}
	if _, err := f.svc.SetScriptFavorite(f.ctx, hqTech, acme.ID, false); err != nil {
		t.Errorf("removing twice: %v", err)
	}

	// A personal preference is not audited.
	if got := f.str(`SELECT count(*)::text FROM audit_log`); got != audits {
		t.Errorf("favorites wrote audit rows: %s -> %s", audits, got)
	}

	// The row policy: a scope that cannot read the script does not see its
	// favorites, whoever they belong to.
	var seen int
	if err := f.db.ReadTx(f.ctx, globexTech.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM script_favorites WHERE script_id = $1`, acme.ID).Scan(&seen)
	}); err != nil || seen != 0 {
		t.Errorf("Globex's scope sees Acme's favorites: %d %v", seen, err)
	}
	if _, err := f.svc.SetScriptFavorite(f.ctx, hqTech2, acme.ID, true); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM script_favorites`); n != "2" {
		t.Fatalf("rows: %s", n)
	}

	// Cascades: a deleted script and a deleted person take their favorites.
	if err := f.svc.DeleteScript(f.ctx, super, acme.ID); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM script_favorites`); n != "1" {
		t.Errorf("after deleting the script: %s", n)
	}
	f.asOwner(`DELETE FROM users WHERE email = 'hqtech@example.com'`)
	if n := f.str(`SELECT count(*)::text FROM script_favorites`); n != "0" {
		t.Errorf("after deleting the user: %s", n)
	}
}
