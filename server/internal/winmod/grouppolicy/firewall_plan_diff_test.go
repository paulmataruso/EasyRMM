package grouppolicy

import (
	"encoding/json"
	"strings"
	"testing"
)

// The plan's diff is stored as jsonb, which refuses a NUL character. A registry policy file is UTF-16 text, full of NULs,
// so adding a firewall rule answered 500 until the diff listed the file's entries instead of its bytes.
func TestFirewallPlanDiffHasNoNul(t *testing.T) {
	in, allow := "Inbound", "Allow"
	add := EditRequest{Area: AreaFirewall, Firewall: []FwRuleEdit{{Fields: FwFields{DisplayName: strp("Print"), Direction: &in, Action: &allow}}}}
	pol := polWith(t, map[string]string{"{R1}": fwExisting})
	for name, files := range map[string]map[string][]byte{"no policy file yet": {}, "a policy file": {pathRegistryPol: pol}} {
		out, err := BuildEdit(add, files)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		raw, err := json.Marshal(out.Diff)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(raw), `\u0000`) {
			t.Errorf("%s: the diff holds a NUL, which the database refuses: %s", name, raw)
		}
		found := false
		for _, d := range out.Diff {
			if d.Op == "+" && strings.Contains(d.Text, "Name=Print") {
				found = true
			}
		}
		if !found {
			t.Errorf("%s: the new rule is not in the diff: %+v", name, out.Diff)
		}
	}
}

// A binary file that is not a registry policy file is named, not printed.
func TestDiffFileNamesBinaryFiles(t *testing.T) {
	d := diffFile("Machine/odd.bin", nil, []byte{'a', 0, 'b', 0}, false)
	for _, l := range d {
		if strings.ContainsRune(l.Text, 0) {
			t.Errorf("a NUL in the diff: %q", l.Text)
		}
	}
}
