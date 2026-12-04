package oscal

import (
	"encoding/json"
	"sort"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess/report"
)

// PlanFileName is the file name of the assessment plan in a bundle. The results import it by this name.
const PlanFileName = "assessment-plan.oscal.json"

// Plan writes the assessment as an OSCAL assessment plan (the document the results' import-ap points to): the
// system security plan it imports, the requirements to be assessed (reviewed controls, as the results name them),
// the scope as the subjects, and one task that says what is assessed and by whom. EasyRMM keeps the plan in the
// assessment itself, so this is the same scope and the same requirements in OSCAL's words; it adds no step that the
// assessment does not have.
func Plan(r *report.Report) ([]byte, error) {
	controls := []any{}
	for _, q := range r.Requirements {
		controls = append(controls, map[string]any{"control-id": ControlPrefix + clean(q.NistID)})
	}
	subjects := planSubjects(r)
	title := "Assess " + r.OrgName + " against " + r.Framework
	desc := "The assessment " + r.Title + " examines each requirement of " + r.Framework + " " + r.Version + " for the systems in the scope, by objective, and records a determination for each. " +
		"EasyRMM gathers the technical evidence from the computers' stored check results and the person assessing records the rest."
	if r.Assessor != "" {
		desc += " The assessor is " + r.Assessor + "."
	}
	task := map[string]any{
		"uuid":        id(r.AssessmentID, "plan-task"),
		"type":        "action",
		"title":       title,
		"description": desc,
	}
	ap := map[string]any{
		"uuid":     id(r.AssessmentID, "assessment-plan"),
		"metadata": metadata(r, "assessment plan"),
		"import-ssp": map[string]any{
			"href":    "ssp.oscal.json",
			"remarks": "The system security plan EasyRMM exports for the same assessment.",
		},
		"reviewed-controls": map[string]any{
			"control-selections": []any{map[string]any{"include-controls": controls}},
		},
		"tasks": []any{task},
	}
	if len(subjects) > 0 {
		ap["assessment-subjects"] = subjects
	}
	return json.MarshalIndent(map[string]any{"assessment-plan": ap}, "", "  ")
}

// planSubjects groups the scope by its category: one assessment subject for each, listing its computers and
// groups (each by a stable identifier made from the assessment and its name).
func planSubjects(r *report.Report) []any {
	byCat := map[string][]report.ScopeItem{}
	for _, s := range r.Scope {
		byCat[s.Category] = append(byCat[s.Category], s)
	}
	cats := make([]string, 0, len(byCat))
	for c := range byCat {
		cats = append(cats, c)
	}
	sort.Strings(cats)
	out := make([]any, 0, len(cats))
	for _, c := range cats {
		items := byCat[c]
		sort.Slice(items, func(i, j int) bool { return items[i].Name < items[j].Name })
		label := c
		if label == "" {
			label = "uncategorized"
		}
		inc := make([]any, 0, len(items))
		for _, it := range items {
			title := it.Name
			if it.Kind == "group" {
				title += " (group)"
			}
			if it.Reason != "" {
				title += ": " + it.Reason
			}
			inc = append(inc, map[string]any{"subject-uuid": id(r.AssessmentID, "subject", it.Kind, it.Name), "type": "inventory-item", "remarks": title})
		}
		out = append(out, map[string]any{
			"type":             "inventory-item",
			"description":      "Assets in the category " + label + " of the assessment's scope.",
			"include-subjects": inc,
		})
	}
	return out
}
