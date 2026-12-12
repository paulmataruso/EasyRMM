package jobs

import (
	"context"
	_ "embed" // the package search scripts
	"encoding/json"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// KindSoftwareSearch is the kind of a package search on a computer (WP-S2):
// the computer's own apt-cache, dnf, Chocolatey or winget is asked which
// packages match a term. It is a script of EasyRMM's own like the software
// jobs, hidden from the Jobs list, and the job is removed a minute after its
// run ends. No agent change is needed.
const KindSoftwareSearch = "software_search"

// Search sources: which package manager of the computer answers. The names
// are the ones the package picker sends.
const (
	SearchAPT    = "apt"
	SearchDNF    = "dnf"
	SearchChoco  = "choco"
	SearchWinget = "winget"
)

// searchDelivery is how long a search waits for the computer to take it and
// answer; the scripts bound the package manager itself (20, 30 and 45 seconds).
// A variable so that a test can shorten it.
var searchDelivery = 90 * time.Second

// Search limits.
const (
	// SearchResults is how many results an answer holds.
	SearchResults = 25
	// searchTimeout is the run's own timeout.
	searchTimeout = 60
	// searchKeep is how long the job stays after its run ended.
	searchKeep = time.Minute
	// maxSearchOutput bounds what a computer's answer may be before it is parsed.
	maxSearchOutput = 64 << 10
)

var (
	//go:embed software/search.sh
	searchLinuxScript string
	//go:embed software/search.ps1
	searchWindowsScript string
)

// searchTerm is what a search term may be: the same characters the package
// ID search takes everywhere (ADR-0105 section 3.5).
var searchTerm = regexp.MustCompile(`^[A-Za-z0-9 ._+:-]{2,64}$`)

// feedName is what the name of one of a computer's Chocolatey sources may be.
var feedName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._ -]{0,63}$`)

// searchSource is what the server knows of a source.
type searchSource struct {
	platform string
	shell    string
	script   string
	manager  string // the manager whose package-name rule an ID must follow
}

var searchSources = map[string]searchSource{
	SearchAPT:    {"linux", agentproto.ShellSh, searchLinuxScript, ManagerSystem},
	SearchDNF:    {"linux", agentproto.ShellSh, searchLinuxScript, ManagerSystem},
	SearchChoco:  {"windows", agentproto.ShellPowerShell, adminOnlyScript + searchWindowsScript, ManagerChocolatey},
	SearchWinget: {"windows", agentproto.ShellPowerShell, adminOnlyScript + searchWindowsScript, ManagerWinget},
}

// SearchPlatform is the platform a source's search runs on, empty for an
// unknown source.
func SearchPlatform(source string) string { return searchSources[source].platform }

// SearchInput asks one computer for the packages that match a term.
type SearchInput struct {
	// Source is SearchAPT, SearchDNF, SearchChoco or SearchWinget.
	Source string `json:"source"`
	// Q is the term: 2 to 64 letters, digits, spaces and . _ + : -, no word
	// starting with a dash.
	Q string `json:"q"`
	// DeviceID is the computer to ask. Zero: the most recently seen online
	// computer of the source's platform that the caller may manage software on.
	DeviceID uuid.UUID `json:"deviceId"`
	// Feed, for Chocolatey only, names one of the computer's own enabled
	// sources. The script checks it against the computer's list.
	Feed string `json:"feed,omitempty"`
}

// SearchItem is one package found. The fields are those of the server's index
// search, so the package picker takes either.
type SearchItem struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Version   string `json:"version"`
	Publisher string `json:"publisher"`
	Summary   string `json:"summary"`
	Source    string `json:"source"`
}

// SearchResult is what a search found and where.
type SearchResult struct {
	Results []SearchItem `json:"results"`
	// Via is always "device" here.
	Via        string    `json:"via"`
	DeviceID   uuid.UUID `json:"deviceId"`
	DeviceName string    `json:"deviceName"`
	// Truncated says there were more than SearchResults matches.
	Truncated bool `json:"truncated"`
	// Note says, in one line, why there are no results or what they reflect.
	Note string `json:"note,omitempty"`
}

// Check reports what is wrong with the request.
func (in SearchInput) Check(f apperr.Fields) {
	_, known := searchSources[in.Source]
	f.Check(known, "source", "Choose apt, dnf, choco or winget.")
	f.Check(searchTerm.MatchString(in.Q), "q", "Search for 2 to 64 letters, digits, spaces and . _ + : -.")
	f.Check(!strings.HasPrefix(in.Q, "-") && !strings.Contains(in.Q, " -"), "q", "No word of a search may start with a dash.")
	f.Check(in.Feed == "" || (in.Source == SearchChoco && feedName.MatchString(in.Feed)), "feed", "A source name applies to Chocolatey and must be a plain name.")
}

func (in SearchInput) args() []string {
	a := []string{in.Source, in.Q}
	if in.Feed != "" {
		a = append(a, in.Feed)
	}
	return a
}

// ChooseSearchDevice returns the computer a search of the source would ask:
// the most recently seen online one of the right platform whose agent can run
// the script and where the caller may manage software. ok is false when there
// is none.
func (s *Service) ChooseSearchDevice(ctx context.Context, c access.Caller, source string) (id uuid.UUID, name string, ok bool, err error) {
	src, known := searchSources[source]
	if !known {
		return uuid.Nil, "", false, apperr.Invalid("source", "Choose apt, dnf, choco or winget.")
	}
	type cand struct {
		id, org, site uuid.UUID
		name          string
	}
	var cands []cand
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.organization_id, d.site_id, d.name FROM devices d
			WHERE d.platform = $1 AND d.agent_public_key IS NOT NULL AND d.replaced_at IS NULL
			AND coalesce(d.agent_online_until > now(), false)
			AND coalesce(`+acceptsNow+`, '{}') @> $2::text[]
			ORDER BY d.agent_last_seen_at DESC NULLS LAST, d.id LIMIT 200`, src.platform, agentproto.ShellRequires(src.shell))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var x cand
			if err := rows.Scan(&x.id, &x.org, &x.site, &x.name); err != nil {
				return err
			}
			cands = append(cands, x)
		}
		return rows.Err()
	})
	if err != nil {
		return uuid.Nil, "", false, err
	}
	for _, x := range cands {
		if c.Can(rbac.PermSoftwareManage, rbac.Site(x.org, x.site)) && c.Can(rbac.PermDeviceView, rbac.Site(x.org, x.site)) {
			return x.id, x.name, true, nil
		}
	}
	return uuid.Nil, "", false, nil
}

// SearchOnDevice asks a computer's package manager for the packages that
// match a term, and waits for the answer. The caller needs software.manage on
// the computer (the same rule as installing there); a computer outside the
// caller's scope is refused like any job's. The term is not recorded: the
// audit record names the source and the computer only, and the job goes a
// minute after its run ends.
func (s *Service) SearchOnDevice(ctx context.Context, c access.Caller, in SearchInput) (*SearchResult, error) {
	f := apperr.Fields{}
	in.Check(f)
	if err := f.Err(); err != nil {
		return nil, err
	}
	src := searchSources[in.Source]
	res := &SearchResult{Results: []SearchItem{}, Via: "device"}
	if in.DeviceID == uuid.Nil {
		id, _, ok, err := s.ChooseSearchDevice(ctx, c, in.Source)
		if err != nil {
			return nil, err
		}
		if !ok {
			res.Note = "No online " + platformName([]string{src.platform}) + " computer of yours is available to search."
			return res, nil
		}
		in.DeviceID = id
	}
	sp := &spec{
		kind: KindSoftwareSearch, name: "Package search (" + in.Source + ")", shell: src.shell, body: src.script, args: in.args(),
		timeout: searchTimeout, ttl: searchDelivery, auditAction: "software.package_search",
		details: map[string]any{"source": in.Source},
	}
	r := rule{perm: rbac.PermSoftwareManage, verb: "manage software", platforms: []string{src.platform}, runsOn: "This search runs on",
		requires: agentproto.ShellRequires(src.shell), what: "package searches"}
	var devName string
	var runID uuid.UUID
	sp.inserted = func(ctx context.Context, tx pgx.Tx, jobID uuid.UUID, _ time.Time) error {
		return tx.QueryRow(ctx, `SELECT id FROM job_runs WHERE job_id = $1`, jobID).Scan(&runID)
	}
	job, err := s.create(ctx, c, 1, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		ts, err := s.targets(ctx, tx, c, []uuid.UUID{in.DeviceID}, r)
		if err == nil && len(ts) == 1 {
			devName = ts[0].name
		}
		return ts, err
	})
	if err != nil {
		return nil, err
	}
	res.DeviceID, res.DeviceName = in.DeviceID, devName
	defer s.dropSearchJob(job.ID)
	sys := access.System("package search")
	run, err := s.awaitSearch(ctx, sys, runID)
	if err != nil {
		// The caller left, or the computer never answered: the run is
		// withdrawn so that it does not start later.
		_ = s.cancelSearch(sys, job.ID)
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		res.Note = devName + " did not answer in time."
		return res, nil
	}
	var out string
	if run.Status == StatusSucceeded || run.Status == StatusFailed {
		o, err := s.ReadOutput(ctx, sys, run.ID)
		if err != nil {
			return nil, err
		}
		out = o.Stdout
		if o.StdoutTruncated {
			out = ""
		}
	}
	items, truncated, note := ParseSearchOutput(in.Source, run.Status, run.ExitCode, out)
	res.Results, res.Truncated, res.Note = items, truncated, note
	if note == "" && len(items) > 0 {
		res.Note = "Results from " + devName + "'s " + searchSourceNoun(in.Source) + "."
	} else if note == "" {
		res.Note = "Nothing in " + devName + "'s " + searchSourceNoun(in.Source) + " matches that."
	}
	return res, nil
}

func searchSourceNoun(source string) string {
	switch source {
	case SearchAPT:
		return "package lists, as of its last apt update"
	case SearchDNF:
		return "repositories"
	case SearchChoco:
		return "Chocolatey sources"
	}
	return "winget source"
}

// awaitSearch waits until the run has ended, polling its status.
func (s *Service) awaitSearch(ctx context.Context, sys access.Caller, run uuid.UUID) (*Run, error) {
	deadline := s.now().Add(searchDelivery + 5*time.Second)
	for {
		r, err := s.GetRun(ctx, sys, run)
		if err != nil {
			return nil, err
		}
		if !r.open() {
			return r, nil
		}
		if s.now().After(deadline) {
			return nil, context.DeadlineExceeded
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(300 * time.Millisecond):
		}
	}
}

// cancelSearch withdraws a search's run, with a context of its own: the
// request's may be the one that ended.
func (s *Service) cancelSearch(sys access.Caller, job uuid.UUID) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, err := s.CancelJob(ctx, sys, job)
	return err
}

// ParseSearchOutput turns the output of the search script into results. A
// run that did not succeed, or printed something that is not the script's one
// array, answers no results and says why in note. Every field is untrusted
// text from the computer: capped, stripped of control characters, and a row
// whose id is not what the source's package manager accepts is dropped.
func ParseSearchOutput(source, status string, exit *int, stdout string) (items []SearchItem, truncated bool, note string) {
	items = []SearchItem{}
	src, known := searchSources[source]
	if !known {
		return items, false, "Unknown source."
	}
	switch status {
	case StatusSucceeded:
	case StatusTimedOut:
		return items, false, "The search took too long on that computer."
	case StatusCanceled, StatusExpired:
		return items, false, "The computer did not take the search in time."
	default:
		return items, false, searchFailure(stdout, exit)
	}
	if len(stdout) > maxSearchOutput {
		return items, false, "The computer's answer was too large to use."
	}
	var raw []struct {
		ID        string `json:"id"`
		Name      string `json:"name"`
		Version   string `json:"version"`
		Publisher string `json:"publisher"`
		Summary   string `json:"summary"`
	}
	dec := json.NewDecoder(strings.NewReader(strings.TrimSpace(strings.TrimPrefix(stdout, "\xef\xbb\xbf"))))
	if err := dec.Decode(&raw); err != nil || dec.More() {
		return items, false, "The computer's answer could not be read."
	}
	rule := managers[src.manager].pkg
	seen := map[string]bool{}
	for _, r := range raw {
		id := cleanSearchText(r.ID, 128)
		if !rule.MatchString(id) || seen[strings.ToLower(id)] {
			continue
		}
		seen[strings.ToLower(id)] = true
		if len(items) == SearchResults {
			truncated = true
			break
		}
		name := cleanSearchText(r.Name, 128)
		if name == "" {
			name = id
		}
		ver := cleanSearchText(r.Version, 64)
		if ver != "" && !versionPattern.MatchString(ver) {
			ver = ""
		}
		items = append(items, SearchItem{ID: id, Name: name, Version: ver, Publisher: cleanSearchText(r.Publisher, 128),
			Summary: cleanSearchText(r.Summary, 200), Source: source})
	}
	return items, truncated, ""
}

// searchFailure is the first line the script printed, as the reason, or a
// generic one.
func searchFailure(stdout string, exit *int) string {
	for _, l := range strings.Split(stdout, "\n") {
		if l = cleanSearchText(l, 200); l != "" {
			return l
		}
	}
	if exit != nil {
		return "The search failed on that computer."
	}
	return "The search did not finish."
}

// cleanSearchText drops control characters and invalid UTF-8, collapses
// white space and cuts the text to n runes.
func cleanSearchText(s string, n int) string {
	s = strings.ToValidUTF8(s, "")
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) || r == ' ' || r == ' ' {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if utf8.RuneCountInString(s) > n {
		s = string([]rune(s)[:n])
	}
	return s
}

// SearchSources lists the sources a search can ask for, in the picker's order.
func SearchSources() []string {
	out := make([]string, 0, len(searchSources))
	for k := range searchSources {
		out = append(out, k)
	}
	slices.Sort(out)
	return out
}

// dropSearchJob removes a search's job and run once the answer was read: the
// term is an argument of the job and is not kept. A run that is still open
// (a cancel the computer has not taken yet) is left to purgeSearches.
func (s *Service) dropSearchJob(job uuid.UUID) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM jobs j WHERE j.id = $1 AND j.kind = $2
			AND NOT EXISTS (SELECT 1 FROM job_runs r WHERE r.job_id = j.id AND r.status IN ('queued', 'sent', 'running'))`, job, KindSoftwareSearch)
		return err
	})
	if err != nil {
		s.log.Warn("jobs: a package search's job was not removed", "job", job, "error", err)
	}
}

// purgeSearches removes the jobs of searches that were not removed at once.
func (s *Service) purgeSearches(ctx context.Context, tx pgx.Tx) error {
	_, err := tx.Exec(ctx, `DELETE FROM jobs j WHERE j.kind = $1
		AND j.created_at < now() - make_interval(secs => $2)
		AND NOT EXISTS (SELECT 1 FROM job_runs r WHERE r.job_id = j.id AND r.status IN ('queued', 'sent', 'running'))`,
		KindSoftwareSearch, Kinds[KindSoftwareSearch].keepJob(s).Seconds())
	return err
}
