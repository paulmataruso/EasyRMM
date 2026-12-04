package hardware

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

// The tool prints some counts as numbers and some as strings; neither is a
// zero when it is missing.
func TestRAIDCount(t *testing.T) {
	for in, want := range map[string]int64{`5`: 5, `"7"`: 7, `" 8 "`: 8, `"n/a"`: -1, `null`: -1, ``: -1, `{}`: -1} {
		if got := raidCount(json.RawMessage(in)); got != want {
			t.Errorf("%q: %d, want %d", in, got, want)
		}
	}
}

// The lists are bounded, and a drive whose detail has no state object keeps -1.
func TestParseRAIDShowAllBounds(t *testing.T) {
	var vds, pds []string
	for i := range 80 {
		vds = append(vds, fmt.Sprintf(`{"DG/VD":"%d/%d","TYPE":"RAID0","State":"Optl"}`, i, i))
	}
	for i := range 140 {
		pds = append(pds, fmt.Sprintf(`{"EID:Slt":"1:%d","State":"Onln"}`, i))
	}
	one := `{"Command Status":{"Controller":%d,"Status":"Success"},"Response Data":{"Basics":{"Model":"M"},"Status":{"Controller Status":"Optimal"},"VD LIST":[` +
		strings.Join(vds, ",") + `],"PD LIST":[` + strings.Join(pds, ",") + `],"BBU_Info":[{"State":"Failed"}]}}`
	var ctls []string
	for i := range 10 {
		ctls = append(ctls, fmt.Sprintf(one, i))
	}
	got, err := parseRAIDShowAll([]byte(`{"Controllers":[` + strings.Join(ctls, ",") + `]}`))
	if err != nil || len(got) != 8 || len(got[0].Volumes) != 64 || len(got[0].Drives) != 128 || got[0].Battery != "Failed" {
		t.Fatalf("%v %d", err, len(got))
	}
	if got[0].MemoryCorrectable != -1 {
		t.Errorf("a count the tool did not give: %d", got[0].MemoryCorrectable)
	}
}

func TestApplyDriveDetailsSkipsWhatItCannotRead(t *testing.T) {
	ctls, _ := parseRAIDShowAll(fixture(t, "storcli-call-show-all-degraded.json"))
	applyDriveDetails(ctls, []byte(`{"Controllers":[{"Response Data":{
		"Drive /c0/e252/s0 - Detailed Information":"text",
		"Drive /c0/e252/s1 - Detailed Information":{"Drive /c0/e252/s1 Device attributes":{"SN":"x"}},
		"Drive /c9/e1/s1 - Detailed Information":{"Drive /c9/e1/s1 State":{"Media Error Count":3}},
		"Something else":{}}}]}`))
	for _, d := range ctls[0].Drives {
		if d.MediaErrors != -1 {
			t.Errorf("%s: %d", d.Slot, d.MediaErrors)
		}
	}
}

func TestHoursOr(t *testing.T) {
	v := int64(9)
	if hoursOr(nil) != -1 || hoursOr(&v) != 9 {
		t.Error("hoursOr")
	}
}
