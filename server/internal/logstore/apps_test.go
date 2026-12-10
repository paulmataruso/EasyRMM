package logstore

import (
	"regexp"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

func TestSourceOSAndApp(t *testing.T) {
	for source, want := range map[string][2]string{
		"windows.security":        {"windows", ""},
		"linux.auth":              {"linux", ""},
		"linux.nginx":             {"linux", "nginx"},
		"linux.nginx.access":      {"linux", "nginx"},
		"windows.iis.access":      {"windows", "iis"},
		"windows.dhcp.audit":      {"windows", "dhcp"},
		"custom.backup":           {"", "backup"},
		"journal":                 {"", "journal"},
		"linux.docker.containers": {"linux", "docker"},
	} {
		if os, app := SourceOS(source), SourceApp(source); os != want[0] || app != want[1] {
			t.Errorf("%s: os %q app %q, want %q %q", source, os, app, want[0], want[1])
		}
	}
}

func TestAppPatternMatchesTheSourcesOfTheApplicationsOnly(t *testing.T) {
	re := regexp.MustCompile(appPattern([]string{"nginx", "iis"}))
	for source, want := range map[string]bool{
		"linux.nginx": true, "linux.nginx.access": true, "windows.iis": true, "custom.nginx": true,
		"linux.nginxx": false, "linux.auth": false, "windows.security": false, "linux.apache": false,
	} {
		if re.MatchString(source) != want {
			t.Errorf("%s: matches %v, want %v", source, !want, want)
		}
		// The same answer in Go as in SQL's regular expression.
		q := FleetQuery{Apps: []string{"nginx", "iis"}}
		if q.matchSource(source) != want {
			t.Errorf("%s: matchSource says %v, want %v", source, !want, want)
		}
	}
	q := FleetQuery{OS: "linux", Sources: []string{"linux.nginx", "windows.iis"}}
	if !q.matchSource("linux.nginx") || q.matchSource("windows.iis") || q.matchSource("linux.bind") {
		t.Error("source list and operating system together")
	}
}

func TestFleetQueryChecksOSAndApps(t *testing.T) {
	now := time.Now()
	for name, q := range map[string]FleetQuery{
		"an unknown system":   {OS: "plan9"},
		"a bad application":   {Apps: []string{"ng inx"}},
		"a shouted injection": {Apps: []string{"x|(y"}},
		"too many":            {Apps: make([]string, 21)},
	} {
		if q.Normalise(now) == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	ok := FleetQuery{OS: "linux", Apps: []string{"nginx", "docker"}}
	if err := ok.Normalise(now); err != nil {
		t.Fatal(err)
	}
}

func TestChunksCutAtTheTargetAndNeverMixSites(t *testing.T) {
	org, a, b := uuid.New(), uuid.New(), uuid.New()
	mk := func(n int, site uuid.UUID) smallBlock { return smallBlock{count: n, org: org, site: site} }
	got := chunks([]smallBlock{mk(100, a), mk(200, a), mk(150, a), mk(50, a), mk(10, a), mk(10, b), mk(10, b)})
	var sizes []int
	for _, c := range got {
		sizes = append(sizes, len(c))
	}
	// 100+200+150 reaches 400; 50 and 10 are the rest of site a; site b is its own.
	want := []int{3, 2, 2}
	if len(sizes) != len(want) {
		t.Fatalf("chunks %v", sizes)
	}
	for i := range want {
		if sizes[i] != want[i] {
			t.Fatalf("chunks %v, want %v", sizes, want)
		}
	}
}

func TestHubPublishesToTheViewsThatMatchAndNeverBlocks(t *testing.T) {
	site, other := uuid.New(), uuid.New()
	d := Device{ID: uuid.New(), Organization: uuid.New(), Site: site}
	h := &Hub{subs: map[*Sub]struct{}{}}
	mk := func(q FleetQuery, sites ...uuid.UUID) *Sub {
		s := &Sub{C: make(chan []FleetEvent, 1), q: q, sites: map[uuid.UUID]bool{}, sens: map[uuid.UUID]bool{}, hub: h}
		for _, id := range sites {
			s.sites[id] = true
		}
		_ = s.q.Normalise(time.Now())
		h.subs[s] = struct{}{}
		return s
	}
	evs := []logblock.Event{{Time: time.Now(), Level: "error", ID: "502", Message: "upstream timed out", Sensitive: map[string]string{"cmdline": "secret"}}}
	all := mk(FleetQuery{}, site)
	nginx := mk(FleetQuery{Apps: []string{"nginx"}, Text: "timed"}, site)
	bind := mk(FleetQuery{Apps: []string{"bind"}}, site)
	elsewhere := mk(FleetQuery{}, other)
	byDevice := mk(FleetQuery{Devices: []uuid.UUID{uuid.New()}}, site)

	h.publish(d, "linux.nginx", evs)
	for name, s := range map[string]*Sub{"all": all, "nginx": nginx} {
		select {
		case got := <-s.C:
			if len(got) != 1 || got[0].Device != d.ID || got[0].Sensitive != nil {
				t.Errorf("%s: %+v (command lines go only to those who may see them)", name, got)
			}
		default:
			t.Errorf("%s got nothing", name)
		}
	}
	for name, s := range map[string]*Sub{"bind": bind, "elsewhere": elsewhere, "byDevice": byDevice} {
		select {
		case got := <-s.C:
			t.Errorf("%s got %+v", name, got)
		default:
		}
	}
	// A view that cannot keep up loses events, is counted, and never holds up ingest.
	h.publish(d, "linux.nginx", evs)
	h.publish(d, "linux.nginx", evs)
	if n := all.Dropped(); n != 1 {
		t.Fatalf("dropped %d", n)
	}
	if all.Dropped() != 0 {
		t.Fatal("the count is not reset")
	}
	all.Close()
	h.publish(d, "linux.nginx", evs)
	if len(h.subs) != 4 {
		t.Fatalf("a closed view is still subscribed: %d", len(h.subs))
	}
}

func TestSensitiveFieldsAreShownToThoseWhoMaySee(t *testing.T) {
	site := uuid.New()
	d := Device{ID: uuid.New(), Organization: uuid.New(), Site: site}
	h := &Hub{subs: map[*Sub]struct{}{}}
	s := &Sub{C: make(chan []FleetEvent, 1), sites: map[uuid.UUID]bool{site: true}, sens: map[uuid.UUID]bool{site: true}, hub: h}
	_ = s.q.Normalise(time.Now())
	h.subs[s] = struct{}{}
	h.publish(d, "linux.audit", []logblock.Event{{Time: time.Now(), Message: "x", Sensitive: map[string]string{"cmdline": "ls"}}})
	if got := <-s.C; got[0].Sensitive["cmdline"] != "ls" {
		t.Fatalf("%+v", got)
	}
}

func TestFollowLeasesStartRenewAndEnd(t *testing.T) {
	now := time.Now()
	s := &Store{now: func() time.Time { return now }}
	var told []uuid.UUID
	s.OnFollow(func(id uuid.UUID) { told = append(told, id) })
	a, b := uuid.New(), uuid.New()
	s.Follow([]uuid.UUID{a})
	s.Follow([]uuid.UUID{a, b}) // a is fresh: only b is news
	if len(told) != 2 || told[0] != a || told[1] != b {
		t.Fatalf("told %v", told)
	}
	if u := s.FollowUntil(a); !u.Equal(now.Add(FollowLease)) {
		t.Fatalf("until %v", u)
	}
	// Past half its time a renewal is told again; past its end the lease is gone.
	now = now.Add(FollowLease/2 + time.Second)
	s.Follow([]uuid.UUID{a})
	if len(told) != 3 {
		t.Fatalf("a renewal of a lease past half was not told: %v", told)
	}
	now = now.Add(2 * FollowLease)
	if !s.FollowUntil(a).IsZero() {
		t.Fatal("an ended lease is in force")
	}
	var none *Store
	if !none.FollowUntil(a).IsZero() {
		t.Fatal("no store follows")
	}
}
