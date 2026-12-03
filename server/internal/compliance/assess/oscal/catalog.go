package oscal

import (
	"encoding/json"
	"errors"
	"regexp"
	"sort"
	"strings"
	"time"
)

// CatalogRequirement is a requirement of a framework as the catalog carries it.
type CatalogRequirement struct {
	ID    string
	Title string
	// Text is NIST's text of the requirement; empty for a framework that carries ids and our own titles.
	Text string
	// Group is the family or category the requirement sits in, and GroupTitle its name ("" when the group has none).
	Group, GroupTitle string
	// Level is the level the requirement belongs to where the framework has them (CMMC: "1" or "2"); the profile
	// carries it as a property.
	Level string
}

// CatalogObjective is an assessment objective of a requirement (SP 800-171A).
type CatalogObjective struct {
	ReqID, ObjID, Text string
}

// CatalogInput is a framework ready to be written as an OSCAL catalog.
type CatalogInput struct {
	Key, Version, Title, Publisher string
	// Note says where the content came from and under what licence.
	Note         string
	Requirements []CatalogRequirement
	Objectives   []CatalogObjective
	// Generated is the catalog's last-modified time.
	Generated time.Time
}

// ErrEmptyCatalog is a catalog with no requirement: OSCAL needs at least one control.
var ErrEmptyCatalog = errors.New("the framework has no requirements to export")

// controlPrefixes are the control id prefixes of frameworks whose SSP and POA&M exports already name
// requirements by one, so that the catalog and those files agree.
var controlPrefixes = map[string]string{"nist-800-171r2": ControlPrefix}

var notToken = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

// clean makes a string fit what follows the first character of OSCAL's token type (letters, digits, dot, dash
// and underscore): "164.312(a)(1)" becomes "164.312.a.1".
func clean(s string) string { return strings.Trim(notToken.ReplaceAllString(s, "."), ".") }

// token is clean for a whole token, which must begin with a letter or an underscore.
func token(s string) string {
	s = clean(s)
	if s == "" || !(s[0] >= 'A' && s[0] <= 'Z' || s[0] >= 'a' && s[0] <= 'z' || s[0] == '_') {
		s = "x" + s
	}
	return s
}

// ControlID is the OSCAL control id of a requirement of a framework.
func ControlID(frameworkKey, reqID string) string {
	p, ok := controlPrefixes[frameworkKey]
	if !ok {
		p = token(frameworkKey) + "_"
	}
	return p + clean(reqID)
}

// Catalog writes a framework as an OSCAL catalog. The requirements are grouped by their family or category
// when they have one. Objectives are parts of their control, as NIST writes SP 800-171A's. Control ids are
// stable, and so is the catalog's uuid, so the same framework gives the same file.
func Catalog(in CatalogInput) ([]byte, error) {
	if len(in.Requirements) == 0 {
		return nil, ErrEmptyCatalog
	}
	objs := map[string][]CatalogObjective{}
	for _, o := range in.Objectives {
		objs[o.ReqID] = append(objs[o.ReqID], o)
	}
	seen := map[string]string{}
	type grp struct {
		title    string
		controls []any
	}
	groups := map[string]*grp{}
	var order []string
	var loose []any
	for _, r := range in.Requirements {
		cid := ControlID(in.Key, r.ID)
		if other, dup := seen[cid]; dup {
			return nil, errors.New("requirements " + other + " and " + r.ID + " would share the control id " + cid)
		}
		seen[cid] = r.ID
		ctl := map[string]any{"id": cid, "title": r.Title}
		var parts []any
		if strings.TrimSpace(r.Text) != "" {
			parts = append(parts, map[string]any{"id": cid + "_smt", "name": "statement", "prose": r.Text})
		}
		if list := objs[r.ID]; len(list) > 0 {
			sort.SliceStable(list, func(i, j int) bool { return list[i].ObjID < list[j].ObjID })
			var sub []any
			for _, o := range list {
				sub = append(sub, map[string]any{
					"id": cid + "_obj." + clean(o.ObjID), "name": "assessment-objective",
					"props": []any{map[string]any{"name": "label", "value": r.ID + "[" + o.ObjID + "]"}},
					"prose": o.Text,
				})
			}
			parts = append(parts, map[string]any{"id": cid + "_obj", "name": "assessment-objective", "prose": "Determine if:", "parts": sub})
		}
		if parts != nil {
			ctl["parts"] = parts
		}
		if r.Group == "" {
			loose = append(loose, ctl)
			continue
		}
		g := groups[r.Group]
		if g == nil {
			t := r.GroupTitle
			if t == "" {
				t = r.Group
			}
			g = &grp{title: t}
			groups[r.Group] = g
			order = append(order, r.Group)
		}
		g.controls = append(g.controls, ctl)
	}
	cat := map[string]any{
		"uuid": id("catalog", in.Key, in.Version),
		"metadata": map[string]any{
			"title":         in.Title,
			"last-modified": stamp(in.Generated),
			"version":       in.Version,
			"oscal-version": Version,
			"remarks":       in.Note,
		},
	}
	if len(order) > 0 {
		var gs []any
		for _, k := range order {
			gs = append(gs, map[string]any{"id": token(in.Key) + "-" + strings.ToLower(token(k)), "title": groups[k].title, "controls": groups[k].controls})
		}
		cat["groups"] = gs
	}
	if len(loose) > 0 {
		cat["controls"] = loose
	}
	return json.MarshalIndent(map[string]any{"catalog": cat}, "", "  ")
}
