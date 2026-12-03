package admx

import (
	"sort"
	"strings"
)

// Hit is a search result: a setting and why it matched.
type Hit struct {
	Policy *Policy
	Score  int
}

// Search finds settings whose name, explanation, registry key or value name hold every word of the query. A match in the
// name ranks first, then the registry path, then the explanation. class is "" (all), "Machine" or "User": a setting of class
// Both is in each. The result is cut to limit.
func (c *Catalogue) Search(q, class string, limit int) []Hit {
	words := strings.Fields(strings.ToLower(q))
	var out []Hit
	for _, p := range c.Policies {
		if class != "" && p.Class != class && p.Class != "Both" {
			continue
		}
		score, ok := 0, true
		for _, w := range words {
			switch {
			case strings.Contains(strings.ToLower(p.Display), w):
				score += 4
			case strings.Contains(strings.ToLower(p.Key+"\n"+p.ValueName+"\n"+p.Name), w):
				score += 2
			case strings.Contains(p.lower, w):
				score++
			default:
				ok = false
			}
		}
		if ok {
			out = append(out, Hit{Policy: p, Score: score})
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Score > out[j].Score })
	if limit > 0 && len(out) > limit {
		out = out[:limit]
	}
	return out
}

// Path is a category's full display path, from the root, for example "System > Windows Time Service".
func (c *Catalogue) Path(cat string) string {
	var parts []string
	seen := map[string]bool{}
	for id := cat; id != "" && !seen[id]; {
		seen[id] = true
		cc, ok := c.Categories[id]
		if !ok {
			break
		}
		parts = append([]string{cc.Display}, parts...)
		id = cc.Parent
	}
	return strings.Join(parts, " > ")
}

// Locate finds the setting a registry value belongs to: the policy's own value, an element's value, or (for a list) any
// value under the element's key. It returns nil when no template describes the value.
func (c *Catalogue) Locate(key, valueName string) *Policy {
	if c.index == nil {
		c.index = map[string]*Policy{}
		for _, p := range c.Policies {
			if p.ValueName != "" {
				c.index[pk(p.Key, p.ValueName)] = p
			}
			for _, it := range append(append([]ListItem{}, p.EnabledList...), p.DisabledList...) {
				c.index[pk(it.Key, it.ValueName)] = p
			}
			for _, e := range p.Elements {
				if e.Type == "list" {
					c.index[pk(e.Key, "")] = p
				} else if e.ValueName != "" {
					c.index[pk(e.Key, e.ValueName)] = p
				}
			}
		}
	}
	if target, ok := IsDeleteMarker(valueName); ok {
		valueName = target
	}
	if p, ok := c.index[pk(key, valueName)]; ok {
		return p
	}
	return c.index[pk(key, "")]
}

// Change is one difference between two Registry.pol files.
type Change struct {
	Key       string `json:"key"`
	ValueName string `json:"valueName"`
	Kind      string `json:"kind"` // added, removed, changed
	Before    string `json:"before,omitempty"`
	After     string `json:"after,omitempty"`
	Type      string `json:"type,omitempty"`
	Setting   string `json:"setting,omitempty"` // a template's name for it, when one describes it
}

func describe(e PolEntry) string {
	if _, ok := IsDeleteMarker(e.Value); ok {
		return "(delete)"
	}
	return e.Text()
}

// Diff lists what changed from a to b, sorted by key and value name. When a catalogue is given each change carries the
// name of the setting it belongs to.
func Diff(a, b []PolEntry, c *Catalogue) []Change {
	ia, ib := indexPol(a), indexPol(b)
	var out []Change
	name := func(e PolEntry) string {
		if c == nil {
			return ""
		}
		if p := c.Locate(e.Key, e.Value); p != nil {
			return p.Display
		}
		return ""
	}
	for k, ea := range ia {
		eb, ok := ib[k]
		switch {
		case !ok:
			out = append(out, Change{Key: ea.Key, ValueName: ea.Value, Kind: "removed", Before: describe(ea), Type: TypeName(ea.Type), Setting: name(ea)})
		case ea.Type != eb.Type || string(ea.Data) != string(eb.Data):
			out = append(out, Change{Key: eb.Key, ValueName: eb.Value, Kind: "changed", Before: describe(ea), After: describe(eb), Type: TypeName(eb.Type), Setting: name(eb)})
		}
	}
	for k, eb := range ib {
		if _, ok := ia[k]; !ok {
			out = append(out, Change{Key: eb.Key, ValueName: eb.Value, Kind: "added", After: describe(eb), Type: TypeName(eb.Type), Setting: name(eb)})
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if x, y := strings.ToLower(out[i].Key), strings.ToLower(out[j].Key); x != y {
			return x < y
		}
		return strings.ToLower(out[i].ValueName) < strings.ToLower(out[j].ValueName)
	})
	return out
}
