package pkgindex

import (
	"context"
	"encoding/xml"
	"errors"
	"io"
	"net/url"
	"regexp"
	"strings"
	"time"
)

// chocoFeedURL lists the latest version of every package of the Chocolatey
// community repository, in pages of 40 that the feed chains with a "next"
// link. The community site rate-limits, so pages are fetched one a second.
const chocoFeedURL = "https://community.chocolatey.org/api/v2/Packages()?$filter=IsLatestVersion&$orderby=Id"

const (
	maxChocoPages = 1500 // about 60,000 packages; there are about 10,000
	maxChocoPage  = 2 << 20
)

// chocoPageDelay is the pause between pages; tests set it to zero.
var chocoPageDelay = time.Second

var chocoID = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$`)

type chocoFeed struct {
	Links []struct {
		Rel  string `xml:"rel,attr"`
		Href string `xml:"href,attr"`
	} `xml:"link"`
	Entries []struct {
		Title   string `xml:"title"`
		Summary string `xml:"summary"`
		Author  struct {
			Name string `xml:"name"`
		} `xml:"author"`
		Props struct {
			Version string `xml:"Version"`
			Title   string `xml:"Title"`
		} `xml:"properties"`
	} `xml:"entry"`
}

// parseChocoPage reads one page of the feed: its packages and the link to the
// next page, empty on the last.
func parseChocoPage(r io.Reader) (rows []Row, next string, err error) {
	var feed chocoFeed
	if err := xml.NewDecoder(&limited{r: r, n: maxChocoPage}).Decode(&feed); err != nil {
		return nil, "", errors.New("the Chocolatey feed is not readable")
	}
	for _, l := range feed.Links {
		if l.Rel == "next" {
			next = l.Href
		}
	}
	for _, e := range feed.Entries {
		id := strings.TrimSpace(e.Title)
		if !chocoID.MatchString(id) {
			continue
		}
		name := clip(e.Props.Title, 200)
		if name == "" {
			name = id
		}
		rows = append(rows, Row{ID: id, Name: name, Version: clip(e.Props.Version, 100),
			Summary: clip(e.Summary, 300), Extra: clip(e.Author.Name, 200)})
	}
	return rows, next, nil
}

// fetchChoco pulls the whole feed. The feed has no change marker, so a run
// always reads every page, and the swap in Replace handles additions, new
// versions and removals alike.
func (f *fetcher) fetchChoco(ctx context.Context) ([]Row, map[string]string, error) {
	u := chocoFeedURL
	if f.chocoURL != "" {
		u = f.chocoURL
	}
	return f.fetchChocoFrom(ctx, u)
}

func (f *fetcher) fetchChocoFrom(ctx context.Context, next string) ([]Row, map[string]string, error) {
	var all []Row
	for page := 0; next != ""; page++ {
		if page >= maxChocoPages {
			return nil, nil, errors.New("the Chocolatey feed has more pages than the limit")
		}
		if page > 0 && chocoPageDelay > 0 {
			select {
			case <-time.After(chocoPageDelay):
			case <-ctx.Done():
				return nil, nil, ctx.Err()
			}
		}
		resp, err := f.get(ctx, next, "")
		if err != nil {
			return nil, nil, err
		}
		rows, link, err := parseChocoPage(resp.Body)
		_ = resp.Body.Close()
		if err != nil {
			return nil, nil, err
		}
		all = append(all, rows...)
		if len(all) > MaxRows {
			return nil, nil, errors.New("the Chocolatey feed is larger than the limit")
		}
		next = ""
		if link != "" {
			base, _ := url.Parse(chocoFeedURL)
			u, err := base.Parse(link)
			if err != nil {
				return nil, nil, errors.New("the Chocolatey feed has a bad link")
			}
			next = u.String()
		}
	}
	if len(all) == 0 {
		return nil, nil, errors.New("the Chocolatey feed is empty")
	}
	return all, map[string]string{}, nil
}
