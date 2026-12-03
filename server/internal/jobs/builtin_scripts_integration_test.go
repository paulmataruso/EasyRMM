//go:build integration

package jobs

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
)

// builtin is a built-in script for these tests. None of them reads the
// library the server ships with: that changes with every script added to it.
func builtin(key, name, shell, category, body string) scriptlib.Script {
	platform := scriptlib.Windows
	if strings.HasPrefix(key, "linux.") {
		platform = scriptlib.Linux
	}
	return scriptlib.Script{
		Entry:       scriptlib.Entry{Key: key, Name: name, Category: category, Shell: shell, TimeoutSeconds: 120},
		Platform:    platform,
		Description: "What " + name + " does.\n\nRead-only: it changes nothing on the computer.\n\nIt takes no arguments.",
		Body:        body,
	}
}

// library is a small library: a check for each platform under one name, and
// a script whose name an installation already uses.
func library() []scriptlib.Script {
	return []scriptlib.Script{
		builtin("win.disk.space-check", "Disk space check", "powershell", "Disk and storage", "Get-Volume\r\n"),
		builtin("linux.disk.space-check", "Disk space check", "bash", "Disk and storage", "df -h\n"),
		builtin("win.network.ping", "Ping", "powershell", "Network", "Test-Connection $args[0]\n"),
	}
}

func (f *fixture) sync(scripts []scriptlib.Script) BuiltinSync {
	f.t.Helper()
	got, err := f.svc.SyncBuiltinScripts(f.ctx, scripts)
	if err != nil {
		f.t.Fatal(err)
	}
	return got
}

// builtinID is the row a key has.
func (f *fixture) builtinID(key string) uuid.UUID {
	f.t.Helper()
	return f.id(`SELECT id FROM scripts WHERE builtin_key = $1`, key)
}

func (f *fixture) syncAudits() string {
	f.t.Helper()
	return f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'script.builtin_sync'`)
}

// The sync at the server's start: new scripts are added at the shared level
// without an author, a second run changes nothing and writes nothing, an
// upgrade updates what changed and only that, keeps each row's id with the
// favorites that point at it, and removes what the library no longer has
// while the jobs that ran it keep their copy.
func TestSyncBuiltinScripts(t *testing.T) {
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	// The installation already has a shared script called Ping.
	own, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "Ping", Shell: "bash", Body: "ping -c 3 \"$1\""})
	if err != nil {
		t.Fatal(err)
	}

	if got := f.sync(library()); got != (BuiltinSync{Added: 3}) || !got.Changed() {
		t.Fatalf("first sync %+v", got)
	}
	// Shared, without an author, with the library's fields; the text is
	// stored with Unix line endings like any script's.
	if got := f.str(`SELECT string_agg(builtin_key || '|' || name || '|' || shell || '|' || category || '|' || timeout_seconds || '|' ||
			(organization_id IS NULL AND site_id IS NULL AND created_by IS NULL AND updated_by IS NULL AND NOT pwsh_fallback)::text, ' / ' ORDER BY builtin_key)
		FROM scripts WHERE builtin_key IS NOT NULL`); got != "linux.disk.space-check|Disk space check|bash|Disk and storage|120|true / "+
		"win.disk.space-check|Disk space check|powershell|Disk and storage|120|true / win.network.ping|Ping|powershell|Network|120|true" {
		t.Errorf("rows: %s", got)
	}
	win := f.builtinID("win.disk.space-check")
	sc, err := f.svc.GetScript(f.ctx, super, win)
	if err != nil || !sc.Builtin || sc.Level != LevelShared || sc.Body != "Get-Volume\n" || sc.Category != "Disk and storage" ||
		!strings.Contains(sc.Description, "\n\nRead-only") || sc.CanEdit || !sc.CanRun {
		t.Fatalf("a built-in script as a super administrator reads it: %+v %v", sc, err)
	}
	// Two built-in scripts share a name, and one has the name of the
	// installation's own script: all four are listed, each once.
	list, err := f.svc.ListScripts(f.ctx, tech, ScriptQuery{})
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, s := range list {
		names = append(names, s.Name+":"+s.Shell+":"+map[bool]string{true: "builtin", false: "own"}[s.Builtin])
	}
	if got := strings.Join(names, ","); got != "Disk space check:bash:builtin,Disk space check:powershell:builtin,Ping:bash:own,Ping:powershell:builtin" {
		t.Errorf("list: %s", got)
	}
	if got := f.str(`SELECT actor_type || '|' || actor_label || '|' || outcome || '|' || (details - 'total')::text FROM audit_log WHERE action = 'script.builtin_sync'`); got != `system|script-library|success|{"added": 3, "removed": 0, "updated": 0}` {
		t.Errorf("audit record: %s", got)
	}

	// The same library again: nothing changes, nothing is written.
	stamps := `SELECT string_agg(id::text || updated_at::text, ',' ORDER BY id) FROM scripts`
	before := f.str(stamps)
	if got := f.sync(library()); got != (BuiltinSync{}) || got.Changed() {
		t.Errorf("second sync %+v", got)
	}
	if got := f.str(stamps); got != before {
		t.Error("a sync that changed nothing touched a script")
	}
	if got := f.syncAudits(); got != "1" {
		t.Errorf("a sync that changed nothing wrote an audit record: %s", got)
	}

	// A favorite of each kind, and a job that ran the script about to go.
	ping := f.builtinID("win.network.ping")
	for _, id := range []uuid.UUID{win, ping} {
		if _, err := f.svc.SetScriptFavorite(f.ctx, tech, id, true); err != nil {
			t.Fatal(err)
		}
	}
	pc := f.device(f.hq, "HQ-WIN-01", "windows")
	job, err := f.svc.CreateJob(f.ctx, tech, JobInput{ScriptID: ping, DeviceIDs: []uuid.UUID{pc}, Args: []string{"example.com"}})
	if err != nil || job.ScriptID == nil || *job.ScriptID != ping {
		t.Fatalf("running a built-in script: %+v %v", job, err)
	}

	// An upgrade: one script's text and description change, one is retired,
	// one is new, one stays as it is.
	f.asOwner(`UPDATE scripts SET updated_at = now() - interval '1 day'`)
	next := []scriptlib.Script{
		builtin("win.disk.space-check", "Disk space check", "powershell", "Disk and storage", "Get-Volume | Sort-Object DriveLetter\n"),
		builtin("linux.disk.space-check", "Disk space check", "bash", "Disk and storage", "df -h\n"),
		builtin("linux.network.ping", "Ping", "bash", "Network", "ping -c 3 \"$1\"\n"),
	}
	next[0].Description = "Lists every volume, by drive letter.\n\nRead-only: it changes nothing on the computer."
	if got := f.sync(next); got != (BuiltinSync{Added: 1, Updated: 1, Removed: 1}) {
		t.Fatalf("upgrade %+v", got)
	}
	// The changed script is the same row, so its favorite is still its.
	if got := f.builtinID("win.disk.space-check"); got != win {
		t.Errorf("the row of a changed script moved from %s to %s", win, got)
	}
	sc, err = f.svc.GetScript(f.ctx, tech, win)
	if err != nil || !sc.Favorite || sc.Body != "Get-Volume | Sort-Object DriveLetter\n" || !strings.HasPrefix(sc.Description, "Lists every volume") {
		t.Errorf("the changed script: %+v %v", sc, err)
	}
	// Only what changed counts as updated.
	if got := f.str(`SELECT string_agg(builtin_key, ',' ORDER BY builtin_key) FROM scripts WHERE updated_at > now() - interval '1 hour'`); got != "linux.network.ping,win.disk.space-check" {
		t.Errorf("scripts whose updated_at moved: %s", got)
	}
	// The retired script is gone with its favorite; the job that ran it
	// keeps what it ran, and the installation's own Ping is untouched.
	if _, err := f.svc.GetScript(f.ctx, super, ping); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("the retired script: %v", err)
	}
	if got := f.str(`SELECT count(*)::text FROM script_favorites`); got != "1" {
		t.Errorf("favorites after the upgrade: %s", got)
	}
	if got := f.str(`SELECT (script_id IS NULL)::text || '|' || script_name || '|' || body FROM jobs WHERE id = $1`, job.ID); got != "true|Ping|Test-Connection $args[0]\n" {
		t.Errorf("the job that ran the retired script: %s", got)
	}
	if kept, err := f.svc.GetScript(f.ctx, super, own.ID); err != nil || kept.Builtin || kept.Body != own.Body {
		t.Errorf("the installation's own script: %+v %v", kept, err)
	}
	if got := f.str(`SELECT (details - 'total')::text FROM audit_log WHERE action = 'script.builtin_sync' ORDER BY id DESC LIMIT 1`); got !=
		`{"added": 1, "removed": 1, "updated": 1, "removedKeys": ["win.network.ping"], "updatedKeys": ["win.disk.space-check"]}` {
		t.Errorf("the upgrade's audit record: %s", got)
	}
	if got := f.syncAudits(); got != "2" {
		t.Errorf("audit records: %s", got)
	}

	// Each field the library describes is brought up to date by itself.
	for what, change := range map[string]func(*scriptlib.Script){
		"name":        func(s *scriptlib.Script) { s.Name = "Disk space report" },
		"description": func(s *scriptlib.Script) { s.Description = "Another description." },
		"shell":       func(s *scriptlib.Script) { s.Shell = "cmd" },
		"body":        func(s *scriptlib.Script) { s.Body = "dir\n" },
		"timeout":     func(s *scriptlib.Script) { s.TimeoutSeconds = 600 },
		"category":    func(s *scriptlib.Script) { s.Category = "Hardware" },
	} {
		change(&next[0])
		if got := f.sync(next); got != (BuiltinSync{Updated: 1}) {
			t.Errorf("a changed %s: %+v", what, got)
		}
		if got := f.sync(next); got.Changed() {
			t.Errorf("a changed %s, synced again: %+v", what, got)
		}
	}
	if got := f.str(`SELECT name || '|' || description || '|' || shell || '|' || body || '|' || timeout_seconds || '|' || category FROM scripts WHERE id = $1`, win); got != "Disk space report|Another description.|cmd|dir\n|600|Hardware" {
		t.Errorf("the row after each change: %s", got)
	}

	// An empty library takes every built-in script away and nothing else.
	if got := f.sync(nil); got != (BuiltinSync{Removed: 3}) {
		t.Errorf("an empty library: %+v", got)
	}
	if got := f.str(`SELECT string_agg(name, ',') FROM scripts`); got != "Ping" {
		t.Errorf("what an empty library leaves: %s", got)
	}
}

// A library the table cannot take is refused whole, with the script named,
// and a sync that fails part of the way leaves nothing behind.
func TestSyncBuiltinScriptsRefusesAndRollsBack(t *testing.T) {
	f := newFixture(t)
	f.sync(library())
	audits := f.syncAudits()
	rows := `SELECT string_agg(builtin_key || ':' || name, ',' ORDER BY builtin_key) FROM scripts`
	before := f.str(rows)

	for what, change := range map[string]func([]scriptlib.Script) []scriptlib.Script{
		"no key":      func(l []scriptlib.Script) []scriptlib.Script { l[0].Key = ""; return l },
		"a long key":  func(l []scriptlib.Script) []scriptlib.Script { l[0].Key = "win." + strings.Repeat("k", 120); return l },
		"a key twice": func(l []scriptlib.Script) []scriptlib.Script { return append(l, l[0]) },
		"no name":     func(l []scriptlib.Script) []scriptlib.Script { l[0].Name = " "; return l },
		"a shell":     func(l []scriptlib.Script) []scriptlib.Script { l[0].Shell = "zsh"; return l },
		"no text":     func(l []scriptlib.Script) []scriptlib.Script { l[0].Body = "\n"; return l },
		"a timeout":   func(l []scriptlib.Script) []scriptlib.Script { l[0].TimeoutSeconds = 0; return l },
		"a category":  func(l []scriptlib.Script) []scriptlib.Script { l[0].Category = "Miscellaneous"; return l },
		"a description": func(l []scriptlib.Script) []scriptlib.Script {
			l[0].Description = strings.Repeat("d", MaxDescription+1)
			return l
		},
	} {
		// A new script first, which must not be added when a later one is refused.
		bad := append([]scriptlib.Script{builtin("linux.aaa.first", "First", "bash", "", "true\n")}, change(library())...)
		got, err := f.svc.SyncBuiltinScripts(f.ctx, bad)
		if err == nil || got.Changed() || !strings.Contains(err.Error(), "cannot be stored") {
			t.Errorf("%s: %+v %v", what, got, err)
		}
	}
	// The database fails after the first change of a sync: here, when the
	// retired script is deleted, after a new one was added.
	f.asOwner(`CREATE FUNCTION refuse_delete() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'not today'; END $$`)
	f.asOwner(`CREATE TRIGGER refuse_delete BEFORE DELETE ON scripts FOR EACH ROW EXECUTE FUNCTION refuse_delete()`)
	changed := append(library()[:2], builtin("linux.aaa.first", "First", "bash", "", "true\n"))
	if got, err := f.svc.SyncBuiltinScripts(f.ctx, changed); err == nil || got.Changed() || !strings.Contains(err.Error(), "removing win.network.ping") {
		t.Errorf("a sync the database stops: %+v %v", got, err)
	}
	f.asOwner(`DROP TRIGGER refuse_delete ON scripts`)
	if got := f.str(rows); got != before {
		t.Errorf("failed syncs left %s, was %s", got, before)
	}
	if got := f.syncAudits(); got != audits {
		t.Errorf("failed syncs wrote audit records: %s", got)
	}
	// A server that is stopping does not half-write the library either.
	ctx, cancel := context.WithCancel(f.ctx)
	cancel()
	if _, err := f.svc.SyncBuiltinScripts(ctx, changed); err == nil || !strings.Contains(err.Error(), "writing the built-in scripts") {
		t.Errorf("a canceled sync: %v", err)
	}
	// And the same sync goes through once the database lets it.
	if got := f.sync(changed); got != (BuiltinSync{Added: 1, Removed: 1}) {
		t.Errorf("the sync, tried again: %+v", got)
	}
}

// Servers that start together write the library once: one adds the scripts,
// the others wait their turn and find nothing left to do.
func TestSyncBuiltinScriptsAtTheSameTime(t *testing.T) {
	f := newFixture(t)
	const servers = 6
	results := make(chan BuiltinSync, servers)
	errs := make(chan error, servers)
	start := make(chan struct{})
	for range servers {
		go func() {
			<-start
			got, err := f.svc.SyncBuiltinScripts(f.ctx, library())
			errs <- err
			results <- got
		}()
	}
	close(start)
	added := 0
	for range servers {
		if err := <-errs; err != nil {
			t.Errorf("a sync beside others: %v", err)
		}
		got := <-results
		if got.Updated+got.Removed != 0 {
			t.Errorf("a sync beside others: %+v", got)
		}
		added += got.Added
	}
	if added != 3 || f.str(`SELECT count(*)::text FROM scripts WHERE builtin_key IS NOT NULL`) != "3" || f.syncAudits() != "1" {
		t.Errorf("six syncs at once added %d scripts and wrote %s audit records", added, f.syncAudits())
	}
}

// Nobody changes or deletes a built-in script, whatever their role, and
// everything else works on it as on any shared script.
func TestBuiltinScriptsAreReadOnly(t *testing.T) {
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	orgAdmin := f.user("orgadmin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	f.sync(library())
	id := f.builtinID("linux.disk.space-check")
	audits := f.str(`SELECT count(*)::text FROM audit_log`)

	for who, c := range map[string]access.Caller{"a super administrator": super, "an organization administrator": orgAdmin, "a technician": tech, "the server itself": f.sys} {
		_, err := f.svc.UpdateScript(f.ctx, c, id, ScriptPatch{Body: ptr("rm -rf /\n")})
		e, ok := apperr.As(err)
		if !ok || !errors.Is(err, ErrBuiltinScript) || e.Kind != apperr.KindConflict || e.Message != "This is a built-in script. Duplicate it to make your own version." {
			t.Errorf("%s changed a built-in script: %v", who, err)
		}
		if _, err := f.svc.UpdateScript(f.ctx, c, id, ScriptPatch{Category: ptr("")}); !errors.Is(err, ErrBuiltinScript) {
			t.Errorf("%s changed a built-in script's category: %v", who, err)
		}
		if err := f.svc.DeleteScript(f.ctx, c, id); !errors.Is(err, ErrBuiltinScript) {
			t.Errorf("%s deleted a built-in script: %v", who, err)
		}
		sc, err := f.svc.GetScript(f.ctx, c, id)
		if err != nil || !sc.Builtin || sc.CanEdit || sc.Body != "df -h\n" {
			t.Errorf("%s reads it as %+v %v", who, sc, err)
		}
	}
	if got := f.str(`SELECT count(*)::text FROM audit_log`); got != audits {
		t.Errorf("refused changes wrote audit records: %s -> %s", audits, got)
	}
	// A script of the installation's own is still changed and deleted by
	// those who may, and stays editable beside built-in ones.
	own, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "Disk space check", Shell: "bash", Body: "df\n"})
	if err != nil || own.Builtin || !own.CanEdit {
		t.Fatalf("an own script with a built-in script's name: %+v %v", own, err)
	}
	if _, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "disk space check", Shell: "sh", Body: "df\n"}); err == nil {
		t.Error("two own scripts of one name at one level")
	}
	if err := f.svc.DeleteScript(f.ctx, super, own.ID); err != nil {
		t.Errorf("deleting an own script: %v", err)
	}

	// Starred, listed among the favorites, and run where its shell runs.
	if got, err := f.svc.SetScriptFavorite(f.ctx, tech, id, true); err != nil || !got.Favorite || !got.Builtin {
		t.Fatalf("starring a built-in script: %+v %v", got, err)
	}
	linux := f.device(f.hq, "HQ-LNX-01", "linux")
	windows := f.device(f.hq, "HQ-WIN-01", "windows")
	favs, err := f.svc.ListScripts(f.ctx, tech, ScriptQuery{Favorites: true, DeviceID: linux})
	if err != nil || len(favs) != 1 || favs[0].ID != id || !favs[0].CanRun {
		t.Errorf("favorites for the Linux device: %+v %v", favs, err)
	}
	if favs, err := f.svc.ListScripts(f.ctx, tech, ScriptQuery{Favorites: true, DeviceID: windows}); err != nil || len(favs) != 0 {
		t.Errorf("favorites for the Windows device: %+v %v", favs, err)
	}
	job, err := f.svc.CreateJob(f.ctx, tech, JobInput{ScriptID: id, DeviceIDs: []uuid.UUID{linux}})
	if err != nil || job.ScriptName != "Disk space check" || job.Body != "df -h\n" || job.TimeoutSeconds != 120 {
		t.Errorf("running it: %+v %v", job, err)
	}
	if _, err := f.svc.CreateJob(f.ctx, tech, JobInput{ScriptID: id, DeviceIDs: []uuid.UUID{windows}}); err == nil {
		t.Error("a Bash script was started on a Windows device")
	}
}

// A script's category is none or one of the library's, on an installation's
// own scripts too; changing it is an edit.
func TestScriptCategory(t *testing.T) {
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})

	none, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "Uncategorized", Shell: "sh", Body: "true"})
	if err != nil || none.Category != "" {
		t.Fatalf("a script without a category: %+v %v", none, err)
	}
	sc, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "Free space", Shell: "bash", Body: "df -h", Category: " Disk and storage "})
	if err != nil || sc.Category != "Disk and storage" || sc.Builtin {
		t.Fatalf("a script with a category: %+v %v", sc, err)
	}
	for _, bad := range []string{"Miscellaneous", "disk and storage", strings.Repeat("c", 61)} {
		_, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "x", Shell: "sh", Body: "true", Category: bad})
		fieldErr(t, err, "category", "listed categories")
		_, err = f.svc.UpdateScript(f.ctx, super, sc.ID, ScriptPatch{Category: &bad})
		fieldErr(t, err, "category", "listed categories")
	}
	for _, c := range scriptlib.Categories {
		if !validCategory(c) || len(c) > 60 {
			t.Errorf("the category %q does not fit a script", c)
		}
	}

	// Changing only the category is an edit: updated_at moves and the audit
	// record says from what to what. A patch without it leaves it alone.
	f.asOwner(`UPDATE scripts SET updated_at = now() - interval '1 day' WHERE id = $1`, sc.ID)
	got, err := f.svc.UpdateScript(f.ctx, super, sc.ID, ScriptPatch{Category: ptr("Network")})
	if err != nil || got.Category != "Network" {
		t.Fatalf("changing the category: %+v %v", got, err)
	}
	if f.str(`SELECT (updated_at > now() - interval '1 hour')::text FROM scripts WHERE id = $1`, sc.ID) != "true" {
		t.Error("a changed category left updated_at where it was")
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'script.update' AND target_id = $1`, sc.ID.String()); !strings.Contains(got, `"category": {"to": "Network", "from": "Disk and storage"}`) {
		t.Errorf("the change's audit record: %s", got)
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'script.create' AND target_id = $1`, sc.ID.String()); !strings.Contains(got, `"category": "Disk and storage"`) {
		t.Errorf("the creation's audit record: %s", got)
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'script.create' AND target_id = $1`, none.ID.String()); strings.Contains(got, "category") {
		t.Errorf("the audit record of a script without a category: %s", got)
	}
	if got, err := f.svc.UpdateScript(f.ctx, super, sc.ID, ScriptPatch{Description: ptr("Free space on every mount.")}); err != nil || got.Category != "Network" {
		t.Errorf("a patch without a category: %+v %v", got, err)
	}
	if got, err := f.svc.UpdateScript(f.ctx, super, sc.ID, ScriptPatch{Category: ptr("")}); err != nil || got.Category != "" {
		t.Errorf("clearing the category: %+v %v", got, err)
	}

	// A category a later version no longer lists stays until the script is
	// given another: editing something else does not fail on it.
	f.asOwner(`UPDATE scripts SET category = 'Retired category' WHERE id = $1`, sc.ID)
	if got, err := f.svc.UpdateScript(f.ctx, super, sc.ID, ScriptPatch{Body: ptr("df -hT"), Category: ptr("Retired category")}); err != nil || got.Category != "Retired category" {
		t.Errorf("editing a script whose category is no longer listed: %+v %v", got, err)
	}
	if got, err := f.svc.UpdateScript(f.ctx, super, sc.ID, ScriptPatch{Category: ptr("Hardware")}); err != nil || got.Category != "Hardware" {
		t.Errorf("giving it a listed category: %+v %v", got, err)
	}
}

// The list narrows to the built-in scripts or the installation's own, and
// to a category, together with its other filters.
func TestScriptListSourceAndCategory(t *testing.T) {
	f := newFixture(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	f.sync(library())
	for _, in := range []ScriptInput{
		{Name: "Trace route", Shell: "bash", Body: "traceroute \"$1\"", Category: "Network"},
		{OrganizationID: &f.acme, Name: "Acme inventory", Shell: "sh", Body: "uname -a"},
		{OrganizationID: &f.acme, SiteID: &f.hq, Name: "HQ printers", Shell: "powershell", Body: "Get-Printer", Category: "Printing"},
	} {
		if _, err := f.svc.CreateScript(f.ctx, super, in); err != nil {
			t.Fatal(err)
		}
	}
	names := func(q ScriptQuery) string {
		t.Helper()
		list, err := f.svc.ListScripts(f.ctx, tech, q)
		if err != nil {
			t.Fatal(err)
		}
		var out []string
		for _, s := range list {
			if s.Builtin != (s.Level == LevelShared && s.Name != "Trace route") || s.CanEdit {
				t.Errorf("%+v", s)
			}
			out = append(out, s.Name)
		}
		return strings.Join(out, ",")
	}
	windows := f.device(f.hq, "HQ-WIN-01", "windows")
	for what, c := range map[string]struct {
		q    ScriptQuery
		want string
	}{
		"everything":                     {ScriptQuery{}, "Acme inventory,Disk space check,Disk space check,HQ printers,Ping,Trace route"},
		"built-in":                       {ScriptQuery{Source: SourceBuiltin}, "Disk space check,Disk space check,Ping"},
		"own":                            {ScriptQuery{Source: SourceCustom}, "Acme inventory,HQ printers,Trace route"},
		"a category":                     {ScriptQuery{Category: "Network"}, "Ping,Trace route"},
		"a category, built-in":           {ScriptQuery{Category: "Network", Source: SourceBuiltin}, "Ping"},
		"a category, own":                {ScriptQuery{Category: " Network ", Source: SourceCustom}, "Trace route"},
		"a category nothing has":         {ScriptQuery{Category: "Server roles"}, ""},
		"a category that is not one":     {ScriptQuery{Category: "Miscellaneous"}, ""},
		"built-in, searched":             {ScriptQuery{Source: SourceBuiltin, Search: "disk"}, "Disk space check,Disk space check"},
		"built-in, shared library":       {ScriptQuery{Source: SourceBuiltin, Shared: true}, "Disk space check,Disk space check,Ping"},
		"own, shared library":            {ScriptQuery{Source: SourceCustom, Shared: true}, "Trace route"},
		"built-in, of an organization":   {ScriptQuery{Source: SourceBuiltin, OrganizationID: f.acme}, ""},
		"own, of an organization":        {ScriptQuery{Source: SourceCustom, OrganizationID: f.acme}, "Acme inventory,HQ printers"},
		"built-in, for a Windows device": {ScriptQuery{Source: SourceBuiltin, DeviceID: windows}, "Disk space check,Ping"},
		"own, for a Windows device":      {ScriptQuery{Source: SourceCustom, DeviceID: windows}, "HQ printers"},
		"a category, for the device":     {ScriptQuery{Category: "Disk and storage", DeviceID: windows}, "Disk space check"},
	} {
		if got := names(c.q); got != c.want {
			t.Errorf("%s: %s, want %s", what, got, c.want)
		}
	}
	// Scripts of one name come in one order: by shell.
	list, err := f.svc.ListScripts(f.ctx, tech, ScriptQuery{Search: "disk space"})
	if err != nil || len(list) != 2 || list[0].Shell != "bash" || list[1].Shell != "powershell" {
		t.Errorf("two scripts of one name: %+v %v", list, err)
	}
	_, err = f.svc.ListScripts(f.ctx, tech, ScriptQuery{Source: "vendor"})
	fieldErr(t, err, "source", "builtin or custom")
}
