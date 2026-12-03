//go:build integration

package jobs

import (
	"errors"
	"slices"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
)

// shippedLibrary is the library this build ships with. A library that does
// not load fails the test instead of ending the whole test run, which is
// what scriptlib.Scripts does to a server.
func shippedLibrary(t *testing.T) (lib []scriptlib.Script) {
	t.Helper()
	defer func() {
		if p := recover(); p != nil {
			t.Fatalf("the library EasyRMM ships with does not load, so no server built from it starts: %v", p)
		}
	}()
	return scriptlib.Scripts()
}

// TestTheShippedLibraryIsWritten is the release gate between the library
// EasyRMM ships with and an installation's scripts table (ADR-0094): the
// real library, not a list made for a test, is written by the sync the
// server runs at start; a second start finds nothing to do; and every
// script reads back through the service as built in, shared, read-only,
// runnable, with its category, its text and its description. Every other
// test of the sync uses a list of its own, so this is the one that fails
// when a script the authors added is one the table or the service refuses.
func TestTheShippedLibraryIsWritten(t *testing.T) {
	lib := shippedLibrary(t)
	// The list is cut at MaxScripts, and an installation has scripts of its
	// own: a library near that size would push them out of it.
	if len(lib) == 0 || len(lib) > MaxScripts/2 {
		t.Fatalf("the library has %d scripts; the script list holds %d of a whole installation", len(lib), MaxScripts)
	}
	t.Logf("the library has %d scripts", len(lib))
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})

	if got := f.sync(lib); got != (BuiltinSync{Added: len(lib)}) {
		t.Fatalf("the first start: %+v, of %d scripts", got, len(lib))
	}
	// What a restart of the same version does: nothing. A script that the
	// sync stores differently from how the library has it would be updated
	// on every start, and move its updated_at each time.
	if got := f.sync(lib); got != (BuiltinSync{}) {
		t.Fatalf("a second start with the same library: %+v", got)
	}
	if got := f.syncAudits(); got != "1" {
		t.Errorf("audit records of the two starts: %s", got)
	}

	list, err := f.svc.ListScripts(f.ctx, super, ScriptQuery{Source: SourceBuiltin})
	if err != nil || len(list) != len(lib) {
		t.Fatalf("built-in scripts listed: %d of %d, %v", len(list), len(lib), err)
	}
	if own, err := f.svc.ListScripts(f.ctx, super, ScriptQuery{Source: SourceCustom}); err != nil || len(own) != 0 {
		t.Errorf("scripts listed as the installation's own: %d %v", len(own), err)
	}
	// A name is the library's within a platform, and a row's platform is its
	// shell's.
	type name struct{ platform, name string }
	rows := map[name]*Script{}
	for _, sc := range list {
		platforms := agentproto.ShellPlatforms(sc.Shell)
		if len(platforms) != 1 {
			t.Fatalf("%s: the shell %q runs on %v", sc.Name, sc.Shell, platforms)
		}
		key := name{platforms[0], sc.Name}
		if rows[key] != nil {
			t.Errorf("two built-in scripts for %s are called %q", key.platform, key.name)
		}
		rows[key] = sc
	}
	for _, want := range lib {
		row := rows[name{want.Platform, want.Name}]
		if row == nil {
			t.Errorf("%s: not listed as %q for %s", want.Key, want.Name, want.Platform)
			continue
		}
		got, err := f.svc.GetScript(f.ctx, super, row.ID)
		if err != nil {
			t.Errorf("%s: %v", want.Key, err)
			continue
		}
		switch {
		case !got.Builtin || got.CanEdit || !got.CanRun || got.Level != LevelShared || got.OrganizationID != nil || got.SiteID != nil:
			t.Errorf("%s: not a shared, read-only, runnable built-in script: %+v", want.Key, got)
		case got.Category != want.Category || !slices.Contains(scriptlib.Categories, got.Category):
			t.Errorf("%s: category %q, the library's is %q", want.Key, got.Category, want.Category)
		case got.Shell != want.Shell || got.TimeoutSeconds != want.TimeoutSeconds || got.PwshFallback:
			t.Errorf("%s: shell %s and timeout %d, the library's are %s and %d", want.Key, got.Shell, got.TimeoutSeconds, want.Shell, want.TimeoutSeconds)
		case got.Body != normalizeBody(want.Body) || got.SHA256 != bodyHash(normalizeBody(want.Body)):
			t.Errorf("%s: its text is not the library's", want.Key)
		case got.Description != want.Description || got.Description == "":
			t.Errorf("%s: its description is not the library's: %q", want.Key, got.Description)
		}
		// Nobody changes or deletes it, the administrator of everything included.
		if _, err := f.svc.UpdateScript(f.ctx, super, row.ID, ScriptPatch{Description: ptr("mine")}); !errors.Is(err, ErrBuiltinScript) {
			t.Errorf("%s: changed: %v", want.Key, err)
		}
		if err := f.svc.DeleteScript(f.ctx, super, row.ID); !errors.Is(err, ErrBuiltinScript) {
			t.Errorf("%s: deleted: %v", want.Key, err)
		}
	}
	if got := f.str(`SELECT count(*)::text FROM scripts WHERE builtin_key IS NOT NULL`); got != f.str(`SELECT count(*)::text FROM scripts`) {
		t.Errorf("rows after the attempts: %s built in", got)
	}
}
