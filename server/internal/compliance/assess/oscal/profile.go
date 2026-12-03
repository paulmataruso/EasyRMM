package oscal

import (
	"encoding/json"
	"errors"
	"sort"
)

// CatalogFileName is the file name of a framework's catalog export. The profile imports the catalog by this
// name, so the two files sit side by side.
func CatalogFileName(key, version string) string { return key + "-" + version + ".catalog.oscal.json" }

// Profile writes an OSCAL profile of a framework: the set of controls that apply, chosen from the framework's
// own catalog (see Catalog, whose control ids it uses). NIST publishes an OSCAL catalog of SP 800-171 Revision 3
// only, so for Revision 2 and for CMMC the profile imports the catalog EasyRMM writes. Every requirement is
// included. Where a framework marks which requirements belong to the first level (CMMC), the profile adds a
// "level" property to each control through a modification.
func Profile(in CatalogInput) ([]byte, error) {
	if len(in.Requirements) == 0 {
		return nil, ErrEmptyCatalog
	}
	reqs := append([]CatalogRequirement(nil), in.Requirements...)
	sort.SliceStable(reqs, func(i, j int) bool { return reqs[i].ID < reqs[j].ID })
	seen := map[string]string{}
	ids := make([]any, 0, len(reqs))
	var alters []any
	for _, r := range reqs {
		cid := ControlID(in.Key, r.ID)
		if other, dup := seen[cid]; dup {
			return nil, errors.New("requirements " + other + " and " + r.ID + " would share the control id " + cid)
		}
		seen[cid] = r.ID
		ids = append(ids, cid)
		if r.Level != "" {
			alters = append(alters, map[string]any{
				"control-id": cid,
				"adds":       []any{map[string]any{"position": "ending", "props": []any{map[string]any{"name": "level", "value": r.Level}}}},
			})
		}
	}
	p := map[string]any{
		"uuid": id("profile", in.Key, in.Version),
		"metadata": map[string]any{
			"title":         in.Title + " (profile)",
			"last-modified": stamp(in.Generated),
			"version":       in.Version,
			"oscal-version": Version,
			"remarks":       in.Note + " The profile selects every requirement of the framework from the catalog file " + CatalogFileName(in.Key, in.Version) + ", which EasyRMM exports next to it.",
		},
		"imports": []any{map[string]any{
			"href":             CatalogFileName(in.Key, in.Version),
			"include-controls": []any{map[string]any{"with-ids": ids}},
		}},
		"merge": map[string]any{"as-is": true},
	}
	if alters != nil {
		p["modify"] = map[string]any{"alters": alters}
	}
	return json.MarshalIndent(map[string]any{"profile": p}, "", "  ")
}
