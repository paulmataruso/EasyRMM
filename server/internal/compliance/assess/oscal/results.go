package oscal

import (
	"encoding/json"
	"strconv"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess/report"
)

// objectiveTarget is the OSCAL target of a determination: the assessment objective of the requirement's control
// in the SP 800-171 Revision 2 catalog (the same id Catalog writes), or, for a requirement whose objectives are
// not loaded and so has the one whole-requirement determination, the control's statement.
func objectiveTarget(nist, obj string) (kind, target string) {
	cid := ControlPrefix + clean(nist)
	if obj == "*" || obj == "" {
		return "statement-id", cid + "_smt"
	}
	return "objective-id", cid + "_obj." + clean(obj)
}

// Results writes the determinations of an assessment as OSCAL assessment-results: one result holding a finding
// for each objective that has a determination (satisfied or not). An objective not yet determined has no finding,
// since OSCAL has no word for "unknown"; the result's remarks say how many there are. The reviewed controls are
// the requirements of the assessment. import-ap names the assessment plan EasyRMM writes (Plan), which the
// bundle carries beside the results.
func Results(r *report.Report) ([]byte, error) {
	controls := []any{}
	findings := []any{}
	open := 0
	met, notMet, na := 0, 0, 0
	for _, q := range r.Requirements {
		controls = append(controls, map[string]any{"control-id": ControlPrefix + clean(q.NistID)})
		for _, o := range q.Objectives {
			kind, target := objectiveTarget(q.NistID, o.ID)
			label := q.NistID
			if o.ID != "*" && o.ID != "" {
				label += "[" + o.ID + "]"
			}
			var st map[string]any
			switch o.Determination {
			case "met":
				st = map[string]any{"state": "satisfied", "reason": "pass"}
				met++
			case "not_applicable":
				st = map[string]any{"state": "satisfied", "reason": "other", "remarks": "The objective was determined not to apply to the assessed systems."}
				na++
			case "not_met":
				st = map[string]any{"state": "not-satisfied", "reason": "fail"}
				notMet++
			default:
				open++
				continue
			}
			findings = append(findings, map[string]any{
				"uuid":        id(r.AssessmentID, "finding", q.NistID, o.ID),
				"title":       "Objective " + label,
				"description": "The determination for objective " + label + " of requirement " + q.NistID + " (" + q.Title + ") in the assessment " + r.Title + ".",
				"target":      map[string]any{"type": kind, "target-id": target, "status": st},
			})
		}
	}
	result := map[string]any{
		"uuid":        id(r.AssessmentID, "result"),
		"title":       r.Title,
		"description": "The determinations recorded for " + r.OrgName + " in the assessment " + r.Title + " (state: " + r.State + ").",
		"start":       stamp(r.Generated),
		"end":         stamp(r.Generated),
		"reviewed-controls": map[string]any{
			"control-selections": []any{map[string]any{"include-controls": controls}},
		},
		"remarks": strconv.Itoa(met) + " objective(s) met, " + strconv.Itoa(notMet) + " not met, " + strconv.Itoa(na) + " not applicable, " +
			strconv.Itoa(open) + " without a determination yet (left out). " + r.Disclaimer,
	}
	if len(findings) > 0 {
		result["findings"] = findings
	}
	doc := map[string]any{"assessment-results": map[string]any{
		"uuid":     id(r.AssessmentID, "assessment-results"),
		"metadata": metadata(r, "assessment results"),
		"import-ap": map[string]any{
			"href":    PlanFileName,
			"remarks": "The assessment plan EasyRMM exports for the same assessment.",
		},
		"results": []any{result},
	}}
	return json.MarshalIndent(doc, "", "  ")
}
