//go:build integration

package docs_test

import (
	"context"
	"strconv"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/migrations"
)

// TestNotesBecomePagesMigration takes 95801 down, puts notes in the old
// columns, and brings it up again: each non-empty note is a plain-text page
// titled Notes at its level with a first revision by the migration, nothing
// that looks like a secret is searchable, one record is written for each
// organization, the quota counts the bodies, and the columns are gone. Taking
// it down again puts the notes back.
func TestNotesBecomePagesMigration(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	cfg, err := pgx.ParseConfig(inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	cfg.RuntimeParams["role"] = "easyrmm_owner"
	sqlDB := stdlib.OpenDB(*cfg)
	t.Cleanup(func() { _ = sqlDB.Close() })
	provider, err := goose.NewProvider(goose.DialectPostgres, sqlDB, migrations.FS)
	if err != nil {
		t.Fatal(err)
	}
	super, err := pgx.Connect(ctx, inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = super.Close(context.Background()) })
	str := func(sql string, args ...any) string {
		t.Helper()
		var s string
		if err := super.QueryRow(ctx, sql, args...).Scan(&s); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
		return s
	}

	// The migration before this one.
	var before int64
	for _, src := range provider.ListSources() {
		if src.Version < 95801 {
			before = max(before, src.Version)
		}
	}
	if _, err := provider.DownTo(ctx, before); err != nil {
		t.Fatal(err)
	}
	if str(`SELECT count(*)::text FROM information_schema.columns WHERE table_name IN ('organizations', 'sites') AND column_name = 'notes'`) != "2" {
		t.Fatal("the notes columns did not come back")
	}
	secretNote := "Escalate to Ann\nVPN password: hunter2hunter2\nBackup is on the NAS\ngh" + "p_" + strings.Repeat("a", 36)
	keyNote := "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA\n-----END OPENSSH PRIVATE KEY-----\nzebra"
	acme := str(`INSERT INTO organizations (name, notes) VALUES ('Acme', $1) RETURNING id::text`, secretNote)
	str(`INSERT INTO organizations (name, notes) VALUES ('Empty', '  ') RETURNING id::text`)
	plain := str(`INSERT INTO organizations (name) VALUES ('Plain') RETURNING id::text`)
	hq := str(`INSERT INTO sites (organization_id, name, notes) VALUES ($1, 'HQ', 'Loading dock round the back') RETURNING id::text`, acme)
	str(`INSERT INTO sites (organization_id, name, notes) VALUES ($1, 'Branch', '') RETURNING id::text`, acme)
	keys := str(`INSERT INTO sites (organization_id, name, notes) VALUES ($1, 'Keys', $2) RETURNING id::text`, plain, keyNote)

	if _, err := provider.UpTo(ctx, 95801); err != nil {
		t.Fatal(err)
	}
	if str(`SELECT count(*)::text FROM information_schema.columns WHERE table_name IN ('organizations', 'sites') AND column_name = 'notes'`) != "0" {
		t.Fatal("the notes columns are still there")
	}
	if got := str(`SELECT count(*)::text FROM doc_pages`); got != "3" {
		t.Fatalf("%s pages, want 3 (blank and empty notes make none)", got)
	}
	for _, c := range []struct{ org, site, body string }{{acme, "", secretNote}, {acme, hq, "Loading dock round the back"}, {plain, keys, keyNote}} {
		var title, format, body, by, revBy, note string
		var rev, size int
		q := `SELECT p.title, p.format, p.body, p.created_by, r.author_name, r.note, p.revision, r.size_bytes
			FROM doc_pages p JOIN doc_page_revisions r ON r.page_id = p.id AND r.number = 1
			WHERE p.organization_id = $1 AND p.site_id IS NOT DISTINCT FROM nullif($2, '')::uuid`
		if err := super.QueryRow(ctx, q, c.org, c.site).Scan(&title, &format, &body, &by, &revBy, &note, &rev, &size); err != nil {
			t.Fatalf("page of %q: %v", c.site, err)
		}
		if title != "Notes" || format != "text" || body != c.body || by != "migration" || revBy != "migration" || rev != 1 || size != len(c.body) || note == "" {
			t.Errorf("page of %q = %q %q %q %q %q %d %d", c.site, title, format, body, by, revBy, rev, size)
		}
	}
	// The quota counts them.
	want := len(secretNote) + len("Loading dock round the back") + len(keyNote)
	if got := str(`SELECT (coalesce(sum(used_bytes), 0))::text FROM doc_storage_usage`); got != strconv.Itoa(want) {
		t.Errorf("usage %s, want %d", got, want)
	}
	// Found by what is safe in them, never by a line that looks like a secret.
	terms := func(page string) string {
		return str(`SELECT coalesce(string_agg(term, ' ' ORDER BY term), '') FROM doc_search_terms WHERE page_id = $1`, page)
	}
	acmePage := str(`SELECT id::text FROM doc_pages WHERE organization_id = $1 AND site_id IS NULL`, acme)
	got := terms(acmePage)
	for _, in := range []string{"escalate", "nas", "notes", "ann"} {
		if !strings.Contains(" "+got+" ", " "+in+" ") {
			t.Errorf("term %q missing from %q", in, got)
		}
	}
	for _, out := range []string{"hunter2hunter2", "vpn", "password"} {
		if strings.Contains(got, out) {
			t.Errorf("term %q is searchable: %q", out, got)
		}
	}
	if strings.Contains(got, "ghp") {
		t.Errorf("a token's term is searchable: %q", got)
	}
	// A private key block leaves the title alone.
	if got := terms(str(`SELECT id::text FROM doc_pages WHERE site_id = $1`, keys)); got != "notes" {
		t.Errorf("terms of the page with a key: %q", got)
	}
	// One record for each organization that had notes, with the count.
	if got := str(`SELECT string_agg(organization_id::text || ':' || (details->>'count'), ',' ORDER BY organization_id) FROM audit_log WHERE action = 'doc_page.create' AND actor_label = 'migration'`); got != strings.Join(sortedPair(acme+":2", plain+":1"), ",") {
		t.Errorf("records: %s", got)
	}

	// Down puts the notes back.
	if _, err := provider.DownTo(ctx, before); err != nil {
		t.Fatal(err)
	}
	if got := str(`SELECT notes FROM organizations WHERE id = $1`, acme); got != secretNote {
		t.Errorf("organization note after down: %q", got)
	}
	if got := str(`SELECT notes FROM sites WHERE id = $1`, hq); got != "Loading dock round the back" {
		t.Errorf("site note after down: %q", got)
	}
}

func sortedPair(a, b string) []string {
	if a < b {
		return []string{a, b}
	}
	return []string{b, a}
}
