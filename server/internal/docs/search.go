package docs

import (
	"context"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Search (ADR-0066, "Search"): the words of a query are each a prefix of at
// least three characters, and a subject is found when it has a term for
// every word. Terms are taken when a subject is saved, from the title and
// the text without the lines that look like secrets, so search cannot be
// used to find a secret or to confirm a guess at one.

// Limits of a query.
const (
	MaxQueryLength = 200
	MaxQueryWords  = 8
	MinQueryWord   = 3
	SearchPage     = 50
	// Excerpt markers: control characters that no stored text holds,
	// because saves remove them, so the console can split an excerpt at
	// them and show the matches without parsing it as markup.
	ExcerptStart = "\x02"
	ExcerptStop  = "\x03"
)

// Kinds of hit.
const (
	HitPage       = "page"
	HitField      = "field"
	HitCredential = "credential"
)

// SearchQuery is a search. OrgID and SiteID narrow it; without them it
// covers every organization the caller can read.
type SearchQuery struct {
	Q      string
	OrgID  *uuid.UUID
	SiteID *uuid.UUID
	Offset int
}

// SearchHit is one result. For a page, ID is the page and Excerpt a short
// extract of its text with the matches between ExcerptStart and
// ExcerptStop; for a custom field's value, Subject says whose it is
// ("contact:ID", "asset:ID", "site:ID" or "organization:ID") and Excerpt is
// the field's label; for a credential, ID is the credential.
type SearchHit struct {
	Kind           string     `json:"kind"`
	ID             uuid.UUID  `json:"id"`
	Title          string     `json:"title"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         *uuid.UUID `json:"siteId"`
	DeviceID       *uuid.UUID `json:"deviceId,omitempty"`
	Subject        string     `json:"subject,omitempty"`
	Section        string     `json:"section,omitempty"`
	Excerpt        string     `json:"excerpt,omitempty"`
	UpdatedAt      time.Time  `json:"updatedAt"`
}

// SearchResult is a page of hits; More says there are further ones.
type SearchResult struct {
	Hits []SearchHit `json:"hits"`
	More bool        `json:"more"`
}

// QueryWords reads a query into its words: lower-cased runs of letters and
// digits, each at least three characters, at most eight of them, without
// repeats.
func QueryWords(q string) ([]string, error) {
	q = strings.TrimSpace(q)
	if q == "" {
		return nil, apperr.Invalid("q", "Type at least one word of three letters.")
	}
	if utf8.RuneCountInString(q) > MaxQueryLength {
		return nil, apperr.Invalid("q", "Use at most 200 characters.")
	}
	var words []string
	seen := map[string]bool{}
	for _, w := range strings.FieldsFunc(strings.ToLower(q), func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) }) {
		if utf8.RuneCountInString(w) < MinQueryWord {
			return nil, apperr.Invalid("q", "Each word needs at least three characters.")
		}
		if len(w) > 64 {
			return nil, apperr.Invalid("q", "A word is longer than 64 characters.")
		}
		if !seen[w] {
			seen[w] = true
			words = append(words, w)
		}
	}
	if len(words) == 0 {
		return nil, apperr.Invalid("q", "Type at least one word of three letters.")
	}
	if len(words) > MaxQueryWords {
		return nil, apperr.Invalid("q", "Use at most 8 words.")
	}
	return words, nil
}

// termFilter names the organizations (and, for one site, the site) in the
// terms query itself, so the index on (organization_id, term) can be used
// before the policy runs. The policy still decides what is read. next is
// the number of the first placeholder it may use.
func (s *Service) termFilter(ctx context.Context, c access.Caller, q SearchQuery, next int) (cond string, args []any, err error) {
	n := strconv.Itoa(next)
	switch {
	case q.SiteID != nil:
		org, err := s.siteOf(ctx, c, *q.SiteID)
		if err != nil {
			return "", nil, err
		}
		if err := c.Require(rbac.PermDocView, rbac.Site(org, *q.SiteID)); err != nil {
			return "", nil, err
		}
		return ` AND t.organization_id = $` + n + ` AND t.site_id = $` + strconv.Itoa(next+1), []any{org, *q.SiteID}, nil
	case q.OrgID != nil:
		if _, err := s.resolvePageWhere(ctx, c, PageSubjectOrganization, *q.OrgID); err != nil {
			return "", nil, err
		}
		if !c.CanInOrg(rbac.PermDocView, *q.OrgID) {
			return "", nil, apperr.Forbidden()
		}
		return ` AND t.organization_id = $` + n, []any{*q.OrgID}, nil
	case c.Scope.All:
		return "", nil, nil
	}
	orgs := append(append([]uuid.UUID{}, c.Scope.Orgs...), c.Scope.ReadOrgs...)
	if len(orgs) == 0 {
		return ` AND false`, nil, nil
	}
	return ` AND t.organization_id = ANY ($` + n + `)`, []any{orgs}, nil
}

// Search finds pages (and, where later slices add them, custom field values
// and credentials) with every word of the query, titles first, then the
// most recently changed, 50 to a page.
func (s *Service) Search(ctx context.Context, c access.Caller, q SearchQuery) (*SearchResult, error) {
	words, err := QueryWords(q.Q)
	if err != nil {
		return nil, err
	}
	if q.Offset < 0 || q.Offset > 5000 {
		return nil, apperr.Invalid("offset", "Use a number from 0 to 5000.")
	}
	lo := make([]string, len(words))
	hi := make([]string, len(words))
	tsq := make([]string, len(words))
	for i, w := range words {
		lo[i], hi[i] = w, w+"\U0010FFFF"
		tsq[i] = "'" + w + "':*"
	}
	args := []any{lo, hi}
	cond, extra, err := s.termFilter(ctx, c, q, len(args)+1)
	if err != nil {
		return nil, err
	}
	args = append(args, extra...)
	n := len(args)
	args = append(args, len(words), words[0], strings.Join(tsq, " & "),
		"StartSel="+ExcerptStart+", StopSel="+ExcerptStop+", MaxFragments=2, MaxWords=20, MinWords=5", q.Offset)
	ph := func(i int) string { return "$" + strconv.Itoa(n+i) }
	var out []SearchHit
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT p.id, p.title, p.organization_id, p.site_id, p.device_id, p.section, p.updated_at,
				ts_headline('simple', left(p.body, 16384), to_tsquery('simple', `+ph(3)+`), `+ph(4)+`)
			FROM doc_pages p
			WHERE p.deleted_at IS NULL AND p.id IN (
				SELECT t.page_id FROM doc_search_terms t
				JOIN unnest($1::text[], $2::text[]) WITH ORDINALITY AS w(lo, hi, i) ON t.term >= w.lo AND t.term < w.hi
				WHERE t.page_id IS NOT NULL`+cond+`
				GROUP BY t.page_id HAVING count(DISTINCT w.i) = `+ph(1)+`)
			ORDER BY position(`+ph(2)+` in lower(p.title)) > 0 DESC, p.updated_at DESC, p.id
			LIMIT `+strconv.Itoa(SearchPage+1)+` OFFSET `+ph(5), args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			h := SearchHit{Kind: HitPage}
			if err := rows.Scan(&h.ID, &h.Title, &h.OrganizationID, &h.SiteID, &h.DeviceID, &h.Section, &h.UpdatedAt, &h.Excerpt); err != nil {
				return err
			}
			out = append(out, h)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	res := &SearchResult{Hits: []SearchHit{}}
	if len(out) > SearchPage {
		res.More = true
		out = out[:SearchPage]
	}
	for _, h := range out {
		if c.Can(rbac.PermDocView, level(h.OrganizationID, h.SiteID)) {
			res.Hits = append(res.Hits, h)
		}
	}
	return res, nil
}
