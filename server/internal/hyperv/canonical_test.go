package hyperv

import (
	"encoding/json"
	"slices"
	"testing"
)

// The gate decodes a request with json.Number; Reserve must get the canonical types Check gets.
func TestCanonicalParamsGiveReserveInt64(t *testing.T) {
	in := map[string]any{"size": json.Number("4294967296"), "ratio": json.Number("1.5"), "name": "a", "on": true, "none": nil}
	out := canonicalParams(in)
	if v, ok := out["size"].(int64); !ok || v != 4294967296 {
		t.Errorf("size = %#v, want int64", out["size"])
	}
	if v, ok := out["ratio"].(float64); !ok || v != 1.5 {
		t.Errorf("ratio = %#v, want float64", out["ratio"])
	}
	if out["name"] != "a" || out["on"] != true || out["none"] != nil {
		t.Errorf("other values changed: %#v", out)
	}
	if _, still := in["size"].(json.Number); !still {
		t.Error("the request's own map was changed")
	}
}

// Every pre-journal refusal code of the wave 1 packages is on the list (the settle itself is in the jobs integration test).
func TestNotStartedCodesCoverTheWaveOnePreChecks(t *testing.T) {
	for _, c := range []string{"iso_missing", "parent_missing", "insufficient_memory", "vhd_busy", "insufficient_space", "switch_missing", "not_dynamic",
		"not_larger", "below_minimum", "vhd_is_parent", "checkpoint_busy", "checkpoints_disabled", "same_folder"} {
		if !slices.Contains(notStartedCodes, c) {
			t.Errorf("%s is not a not_started code", c)
		}
	}
	for _, c := range []string{"import_disk_outside", "import_changed"} {
		if slices.Contains(notStartedCodes, c) {
			t.Errorf("%s can come from a runner step and must not be listed", c)
		}
	}
}
