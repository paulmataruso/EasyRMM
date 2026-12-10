//go:build integration

package pkgindex

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

func ids(h []Hit) []string {
	var out []string
	for _, x := range h {
		out = append(out, x.ID)
	}
	return out
}

// The swap: additions, new versions and removals land together, a failed run
// keeps the old rows, and search ranks a prefix before a substring before a typo.
func TestStoreReplaceAndSearch(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	st := NewStore(inst.DB)
	tg := Target{SourceWinget, ReleaseAll}

	if _, _, _, ok, err := st.Search(ctx, tg, "git"); err != nil || ok {
		t.Fatalf("an index never loaded answered: ok=%v err=%v", ok, err)
	}
	first := []Row{
		{ID: "Git.Git", Name: "Git", Version: "2.50.0", Extra: "git"},
		{ID: "GitHub.GitHubDesktop", Name: "GitHub Desktop", Version: "3.4"},
		{ID: "Microsoft.PowerToys", Name: "PowerToys", Version: "0.90", Summary: "digit helper"},
		{ID: "Mozilla.Firefox", Name: "Mozilla Firefox", Version: "140"},
		{ID: "Mozilla.Thunderbird", Name: "Mozilla Thunderbird", Version: "140"},
		{ID: "7zip.7zip", Name: "7-Zip", Version: "24.09"},
		{ID: "Dup.One", Name: "old", Version: "1"},
		{ID: "Dup.One", Name: "new", Version: "2"},
	}
	if err := st.Replace(ctx, tg, first, map[string]string{"etag": "v1"}); err != nil {
		t.Fatal(err)
	}
	hits, trunc, state, ok, err := st.Search(ctx, tg, "git")
	if err != nil || !ok || trunc {
		t.Fatalf("search: ok=%v trunc=%v err=%v", ok, trunc, err)
	}
	if got := ids(hits); len(got) < 2 || got[0] != "Git.Git" || got[1] != "GitHub.GitHubDesktop" {
		t.Fatalf("prefix hits must come first: %v", got)
	}
	if state.Rows != 7 || state.FetchedAt == nil {
		t.Fatalf("state = %+v", state)
	}
	// A name or moniker word finds it; a substring does; a typo does.
	for _, c := range []struct{ q, want string }{
		{"firefox", "Mozilla.Firefox"}, {"desktop", "GitHub.GitHubDesktop"}, {"powertoy", "Microsoft.PowerToys"},
		{"thunderbrd", "Mozilla.Thunderbird"}, {"7-zip", "7zip.7zip"}, {"7z", "7zip.7zip"},
	} {
		h, _, _, _, err := st.Search(ctx, tg, c.q)
		if err != nil || !slices.Contains(ids(h), c.want) {
			t.Errorf("%q found %v (err %v), want %s", c.q, ids(h), err, c.want)
		}
	}
	// LIKE characters in a term are text, not patterns.
	for _, q := range []string{"%%", "_i", "a\\"} {
		h, _, _, _, err := st.Search(ctx, tg, q)
		if err != nil {
			t.Fatalf("%q: %v", q, err)
		}
		if q == "%%" && len(h) != 0 {
			t.Errorf("%% matched everything: %v", ids(h))
		}
	}
	// The last of two rows with the same ID wins.
	if h, _, _, _, _ := st.Search(ctx, tg, "Dup.One"); len(h) != 1 || h[0].Name != "new" {
		t.Fatalf("duplicate ID: %+v", h)
	}

	// The next run: a new version, a removal, an addition, all at once.
	second := []Row{
		{ID: "Git.Git", Name: "Git", Version: "2.51.0", Extra: "git"},
		{ID: "Mozilla.Firefox", Name: "Mozilla Firefox", Version: "141"},
		{ID: "VideoLAN.VLC", Name: "VLC media player", Version: "3.0"},
	}
	if err := st.Replace(ctx, tg, second, map[string]string{"etag": "v2"}); err != nil {
		t.Fatal(err)
	}
	if h, _, _, _, _ := st.Search(ctx, tg, "git"); !slices.Equal(ids(h), []string{"Git.Git"}) || h[0].Version != "2.51.0" {
		t.Fatalf("after the swap: %+v", h)
	}
	if h, _, _, _, _ := st.Search(ctx, tg, "thunderbird"); len(h) != 0 {
		t.Fatalf("a removed package is still found: %v", ids(h))
	}
	if h, _, _, _, _ := st.Search(ctx, tg, "vlc"); len(h) != 1 {
		t.Fatalf("an added package is not found: %v", ids(h))
	}
	s2, known, _ := st.GetState(ctx, tg)
	if !known || s2.Rows != 3 || s2.Validators["etag"] != "v2" || s2.Error != "" {
		t.Fatalf("state = %+v", s2)
	}

	// A failed run keeps the rows and says why; an unchanged one clears it.
	if err := st.MarkFailed(ctx, tg, "winget: the host could not be reached."); err != nil {
		t.Fatal(err)
	}
	if h, _, s3, ok, _ := st.Search(ctx, tg, "vlc"); !ok || len(h) != 1 || !strings.Contains(s3.Error, "could not be reached") {
		t.Fatalf("a failed run lost the index: ok=%v %v %+v", ok, ids(h), s3)
	}
	if err := st.MarkChecked(ctx, tg); err != nil {
		t.Fatal(err)
	}
	if s4, _, _ := st.GetState(ctx, tg); s4.Error != "" || s4.Rows != 3 {
		t.Fatalf("state = %+v", s4)
	}

	// Releases do not mix, and a limit stops a result list.
	apt := Target{SourceApt, "ubuntu:24.04"}
	var many []Row
	for i := range 60 {
		many = append(many, Row{ID: fmt.Sprintf("lib%02d-dev", i), Name: fmt.Sprintf("lib%02d-dev", i)})
	}
	if err := st.Replace(ctx, apt, many, nil); err != nil {
		t.Fatal(err)
	}
	h, trunc, _, _, _ := st.Search(ctx, apt, "lib")
	if len(h) != MaxResults || !trunc {
		t.Fatalf("limit: %d %v", len(h), trunc)
	}
	if h, _, _, ok, _ := st.Search(ctx, Target{SourceApt, "ubuntu:22.04"}, "lib"); ok || len(h) != 0 {
		t.Fatal("another release answered")
	}
	// A fast search: 2 and 3 letter terms over a bigger index.
	big := make([]Row, 0, 30000)
	for i := range 30000 {
		big = append(big, Row{ID: fmt.Sprintf("pkg-%05d", i), Name: fmt.Sprintf("Package number %d", i), Version: "1"})
	}
	if err := st.Replace(ctx, Target{SourceChoco, ReleaseAll}, big, nil); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	for _, q := range []string{"pk", "pkg", "pkg-123", "number 29"} {
		if h, _, _, _, err := st.Search(ctx, Target{SourceChoco, ReleaseAll}, q); err != nil || len(h) == 0 {
			t.Fatalf("%q: %d %v", q, len(h), err)
		}
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Errorf("4 searches over 30000 rows took %v", d)
	}
}

func TestReplaceRefusesTooMany(t *testing.T) {
	inst := testdb.New(t)
	rows := make([]Row, MaxRows+1)
	for i := range rows {
		rows[i].ID = fmt.Sprint(i)
	}
	if err := NewStore(inst.DB).Replace(context.Background(), Target{SourceChoco, ReleaseAll}, rows, nil); err == nil {
		t.Fatal("an index over the limit was stored")
	}
}

func TestServiceTargetsReleaseAndRefresh(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	exec := func(sql string, args ...any) (id uuid.UUID) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := exec(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	hq := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	gs := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'GS') RETURNING id`, globex)
	linux := func(org, site uuid.UUID, name, osID, ver string) uuid.UUID {
		id := exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, $3, $3, 'linux', decode(md5($3) || md5($3), 'hex'), now(), now()) RETURNING id`, org, site, name)
		exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), jsonb_build_object('os', jsonb_build_object('id', $2::text, 'version', $3::text))) RETURNING device_id`, id, osID, ver)
		return id
	}
	u1 := linux(acme, hq, "u1", "ubuntu", "24.04")
	linux(acme, hq, "u2", "ubuntu", "24.04")
	linux(acme, hq, "d1", "debian", "12")
	linux(acme, hq, "f1", "fedora", "43")
	linux(acme, hq, "r1", "rhel", "9.4")        // not covered
	linux(acme, hq, "old", "ubuntu", "18.04")   // not covered
	linux(globex, gs, "g1", "almalinux", "9.4") // another organization

	userID := exec(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, _ := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	c := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "admin"})
	viewer := exec(`INSERT INTO users (email, display_name) VALUES ('nobody@acme.test', 'Nobody') RETURNING id`)
	pv, _ := rbac.NewPrincipal(viewer, nil)
	cv := access.User(pv, auth.DataScope(pv), audit.Actor{Type: audit.ActorUser, ID: viewer, Label: "viewer"})

	on := true
	svc := New(db, Config{Audit: audit.New(db, nil), Enabled: func() bool { return on }, Version: "test"})

	// Targets: the two Windows sources always, and the Linux releases in use.
	ts, err := svc.Targets(ctx)
	if err != nil {
		t.Fatal(err)
	}
	want := []Target{{SourceWinget, "all"}, {SourceChoco, "all"}, {SourceApt, "debian:12"}, {SourceApt, "ubuntu:24.04"}, {SourceDnf, "almalinux:9"}, {SourceDnf, "fedora:43"}}
	if !slices.Equal(ts, want) {
		t.Fatalf("targets = %v, want %v", ts, want)
	}

	// Fill the indexes the search will read.
	st := svc.Store()
	_ = st.Replace(ctx, Target{SourceApt, "ubuntu:24.04"}, []Row{{ID: "nginx", Name: "nginx", Version: "1.24"}}, nil)
	_ = st.Replace(ctx, Target{SourceApt, "debian:12"}, []Row{{ID: "nginx", Name: "nginx", Version: "1.22"}}, nil)
	_ = st.Replace(ctx, Target{SourceDnf, "almalinux:9"}, []Row{{ID: "httpd", Name: "httpd"}}, nil)
	_ = st.Replace(ctx, Target{SourceWinget, "all"}, []Row{{ID: "Git.Git", Name: "Git"}}, nil)

	// A named computer picks its release; none named picks the most used one the caller can see.
	a, ok, err := svc.Search(ctx, c, SourceApt, "nginx", u1)
	if err != nil || !ok || a.Release != "ubuntu:24.04" || a.Hits[0].Version != "1.24" || a.IndexedAt == nil {
		t.Fatalf("named: %+v ok=%v err=%v", a, ok, err)
	}
	if a, ok, _ := svc.Search(ctx, c, SourceApt, "nginx", uuid.Nil); !ok || a.Release != "ubuntu:24.04" {
		t.Fatalf("most used: %+v ok=%v", a, ok)
	}
	// The other organization's AlmaLinux is not visible: no index to use, so the caller falls back to a computer.
	if _, ok, err := svc.Search(ctx, c, SourceDnf, "httpd", uuid.Nil); ok || err != nil {
		t.Fatalf("a computer of another organization chose the release: ok=%v err=%v", ok, err)
	}
	// A computer that is not the caller's: no answer from its release.
	g1 := exec(`SELECT id FROM devices WHERE name = 'g1'`)
	if _, ok, _ := svc.Search(ctx, c, SourceDnf, "httpd", g1); ok {
		t.Fatal("another organization's computer chose the release")
	}
	// A caller without software.manage learns nothing from computers.
	if _, ok, _ := svc.Search(ctx, cv, SourceApt, "nginx", u1); ok {
		t.Fatal("a caller without software.manage chose a release")
	}
	// winget and Chocolatey need no computer.
	if a, ok, _ := svc.Search(ctx, c, SourceWinget, "git", uuid.Nil); !ok || a.Release != "all" || len(a.Hits) != 1 {
		t.Fatalf("winget: %+v ok=%v", a, ok)
	}
	// A computer whose release has no index yet: not covered, falls back.
	if _, ok, _ := svc.Search(ctx, c, SourceDnf, "x", exec(`SELECT id FROM devices WHERE name = 'f1'`)); ok {
		t.Fatal("an index never loaded answered")
	}

	// Refresh now: a person without software.manage is refused; with it, the
	// request is audited, returns at once, and the work runs in the background.
	if err := svc.RefreshNow(ctx, cv); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("refresh by a viewer: %v", err)
	}
	on = false
	if err := svc.RefreshNow(ctx, c); !errors.Is(err, apperr.ErrInvalid) {
		t.Fatalf("refresh while lookups are off: %v", err)
	}
	on = true
	if s, _ := svc.Status(ctx); s.Refreshing || !s.Enabled {
		t.Fatalf("status = %+v", s)
	}
}

// refreshOne against stand-in hosts: a good run stores, a failing host keeps the
// old rows and says why, and an unchanged winget source is only checked.
func TestRefreshOne(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	msix := wingetMSIX(t, "2", [][4]string{{"Git.Git", "Git", "", "2.50"}, {"VideoLAN.VLC", "VLC", "vlc", "3.0"}})
	var down, hits int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits++
		switch {
		case down > 0:
			w.WriteHeader(http.StatusBadGateway)
		case r.Header.Get("If-None-Match") == `"e1"`:
			w.WriteHeader(http.StatusNotModified)
		default:
			w.Header().Set("ETag", `"e1"`)
			_, _ = w.Write(msix)
		}
	}))
	defer srv.Close()
	svc := New(inst.DB, Config{Version: "test"})
	svc.f = testFetcher(srv)
	svc.f.wingetURL = srv.URL + "/source2.msix"
	tg := Target{SourceWinget, ReleaseAll}

	if err := svc.refreshOne(ctx, tg); err != nil {
		t.Fatal(err)
	}
	s, known, _ := svc.Store().GetState(ctx, tg)
	if !known || s.Rows != 2 || s.Validators["etag"] != `"e1"` || s.FetchedAt == nil {
		t.Fatalf("state = %+v", s)
	}
	loaded := *s.FetchedAt
	// Unchanged: asked, not reloaded.
	if err := svc.refreshOne(ctx, tg); err != nil {
		t.Fatal(err)
	}
	s, _, _ = svc.Store().GetState(ctx, tg)
	if !s.FetchedAt.Equal(loaded) || s.CheckedAt.Before(loaded) {
		t.Fatalf("an unchanged source was reloaded: %+v", s)
	}
	// The host fails: rows stay, the reason is kept for people.
	down = 1
	if err := svc.refreshOne(ctx, tg); err == nil {
		t.Fatal("a failing host was not reported")
	}
	s, _, _ = svc.Store().GetState(ctx, tg)
	if s.Rows != 2 || !strings.Contains(s.Error, "winget") {
		t.Fatalf("state = %+v", s)
	}
	if h, _, _, ok, _ := svc.Store().Search(ctx, tg, "vlc"); !ok || len(h) != 1 {
		t.Fatal("a failed run lost the index")
	}
	// runDue skips what is fresh and retries a failure only after an hour.
	before := hits
	svc.runDue(ctx, false)
	if hits != before {
		t.Fatal("a failed index was retried at once")
	}
}

// A fetcher whose winget and Chocolatey sources are the test server's, and
// which refuses apt and dnf hosts as the production list would.
func standIn(t *testing.T, svc *Service) *httptest.Server {
	t.Helper()
	chocoPageDelay = 0
	msix := wingetMSIX(t, "2", [][4]string{{"Git.Git", "Git", "", "2.50"}})
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/source2.msix":
			_, _ = w.Write(msix)
		case "/choco":
			_, _ = io.WriteString(w, chocoPage([][3]string{{"git", "VCS", "2.50.0"}}, ""))
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	svc.f = testFetcher(srv)
	svc.f.wingetURL, svc.f.chocoURL = srv.URL+"/source2.msix", srv.URL+"/choco"
	return srv
}

// Refresh now: audited, answers at once, runs in the background, refuses a second start while it runs, and
// brings every index up to date; the daily loop does the same without a request.
func TestRefreshNowAndRun(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	exec := func(sql string, args ...any) (id uuid.UUID) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	userID := exec(`INSERT INTO users (email, display_name) VALUES ('tech@acme.test', 'Tech') RETURNING id`)
	p, _ := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	c := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "tech"})

	svc := New(db, Config{Audit: audit.New(db, nil), Version: "test"})
	standIn(t, svc)
	if err := svc.RefreshNow(ctx, c); err != nil {
		t.Fatal(err)
	}
	if err := svc.RefreshNow(ctx, c); !errors.Is(err, ErrBusy) && err != nil {
		t.Fatalf("a second start while one runs: %v", err)
	}
	waitFor := func(what string, f func() bool) {
		t.Helper()
		for range 200 {
			if f() {
				return
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for %s", what)
	}
	waitFor("the refresh to end", func() bool { s, _ := svc.Status(ctx); return !s.Refreshing })
	sts, _ := svc.Store().States(ctx)
	if len(sts) != 2 || sts[0].Source != SourceChoco || sts[0].Rows != 1 || sts[1].Source != SourceWinget || sts[1].Rows != 1 || sts[0].Error != "" {
		t.Fatalf("states = %+v", sts)
	}
	var n int
	_ = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = 'software.package_index_refresh'`).Scan(&n)
	})
	if n != 1 {
		t.Fatalf("%d audit records of the refresh", n)
	}
	// A refresh is allowed again once it ended.
	if err := svc.RefreshNow(ctx, c); err != nil {
		t.Fatalf("second refresh: %v", err)
	}
	waitFor("the second refresh to end", func() bool { s, _ := svc.Status(ctx); return !s.Refreshing })

	// The daily loop fills a fresh database by itself, only on the server that holds the lock.
	fresh := testdb.New(t)
	loop := New(fresh.DB, Config{Version: "test"})
	standIn(t, loop)
	oldFirst, oldEvery := firstCheckAfter, checkEvery
	firstCheckAfter, checkEvery = 10*time.Millisecond, 50*time.Millisecond
	t.Cleanup(func() { firstCheckAfter, checkEvery = oldFirst, oldEvery })
	rctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() { loop.Run(rctx); close(done) }()
	waitFor("the loop to fill the index", func() bool {
		sts, _ := loop.Store().States(ctx)
		return len(sts) == 2 && sts[0].Rows == 1 && sts[1].Rows == 1
	})
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the loop did not stop")
	}
}

// With lookups off nothing is fetched, and a refresh is refused; a release the
// index does not cover is an error of the step, shown for people.
func TestRefreshSkippedWhenOffAndUnknownRelease(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	svc := New(inst.DB, Config{Enabled: func() bool { return false }, Version: "test"})
	standIn(t, svc)
	svc.runDue(ctx, true)
	if sts, _ := svc.Store().States(ctx); len(sts) != 0 {
		t.Fatalf("an index was fetched with lookups off: %+v", sts)
	}
	on := New(inst.DB, Config{Version: "test"})
	standIn(t, on)
	if err := on.refreshOne(ctx, Target{SourceApt, "ubuntu:18.04"}); err == nil {
		t.Fatal("a release the index does not cover was refreshed")
	}
	if err := on.refreshOne(ctx, Target{SourceDnf, "rhel:9"}); err == nil {
		t.Fatal("a release the index does not cover was refreshed")
	}
	if err := on.refreshOne(ctx, Target{"zypper", "x"}); err == nil {
		t.Fatal("an unknown source was refreshed")
	}
	st, known, _ := on.Store().GetState(ctx, Target{SourceApt, "ubuntu:18.04"})
	if !known || !strings.Contains(st.Error, "not one the index covers") || st.Rows != 0 {
		t.Fatalf("state = %+v", st)
	}
}
