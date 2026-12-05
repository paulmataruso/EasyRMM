package dns

import (
	"encoding/json"
	"os"
	"regexp"
	"testing"
)

func parseZoneList(t *testing.T, out string) ZoneList {
	t.Helper()
	for _, a := range Actions() {
		if a.Name != "dns.zone_list" {
			continue
		}
		res, err := a.ParseResult(out)
		if err != nil || !res.OK {
			t.Fatalf("zone_list: %v %+v", err, res)
		}
		var list ZoneList
		if err := json.Unmarshal(res.Data, &list); err != nil {
			t.Fatal(err)
		}
		return list
	}
	t.Fatal("no dns.zone_list action")
	return ZoneList{}
}

// TestZoneListEveryKind reads the output of the fixed zone_list on a real domain controller
// that held every kind of zone. The old script died with PropertyNotFoundException on the first
// stub, conditional forwarder or secondary zone, because those have no IsSigned property.
func TestZoneListEveryKind(t *testing.T) {
	raw, err := os.ReadFile("testdata/real/dns.zone_list.all_zone_kinds.txt")
	if err != nil {
		t.Fatal(err)
	}
	byName := map[string]Zone{}
	for _, z := range parseZoneList(t, string(raw)).Zones {
		byName[z.Name] = z
		if z.Note != "" {
			t.Errorf("%s: unexpected note %q", z.Name, z.Note)
		}
	}
	cases := []struct {
		name, typ   string
		ds, reverse bool
	}{
		{"easyrmm-test.lab", "primary", true, false},
		{"zz-pri-file.test", "primary", false, false},
		{"zz-pri-ds.test", "primary", true, false},
		{"zz-stub-ds.test", "stub", true, false},
		{"zz-stub-file.test", "stub", false, false},
		{"zz-cf-ds.test", "forwarder", true, false},
		{"zz-sec.test", "secondary", false, false},
		{"0.99.10.in-addr.arpa", "primary", false, true},
		{"0.98.10.in-addr.arpa", "primary", true, true},
		{"0.0.0.0.0.0.0.0.9.9.0.0.0.0.d.f.ip6.arpa", "primary", true, true},
	}
	for _, c := range cases {
		z, ok := byName[c.name]
		if !ok {
			t.Errorf("zone %s is not listed", c.name)
			continue
		}
		if z.Type != c.typ || z.ADIntegrated != c.ds || z.Reverse != c.reverse {
			t.Errorf("%s: got type %s ds %v reverse %v", c.name, z.Type, z.ADIntegrated, z.Reverse)
		}
	}
}

// TestZoneScriptsReadPropertiesThroughGetProp: under strict mode a direct read of a property a
// zone kind lacks throws. Only ZoneName and ZoneType are on every kind; every other zone
// property must go through Get-Prop.
func TestZoneScriptsReadPropertiesThroughGetProp(t *testing.T) {
	direct := regexp.MustCompile(`\$fx_z\.(\w+)`)
	for _, name := range []string{"zone_list", "zone_get"} {
		src, err := scripts.ReadFile("scripts/" + name + ".ps1")
		if err != nil {
			t.Fatal(err)
		}
		for _, m := range direct.FindAllStringSubmatch(string(src), -1) {
			if m[1] != "ZoneName" && m[1] != "ZoneType" {
				t.Errorf("%s reads $fx_z.%s directly; use Get-Prop", name, m[1])
			}
		}
	}
}

// TestZoneNote: a row that could not be read in full carries the reason.
func TestZoneNote(t *testing.T) {
	out := `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"zones":[{"name":"odd.test","type":"stub","adIntegrated":false,"replicationScope":"","dynamicUpdate":"","reverse":false,"paused":false,"shutdown":false,"signed":false,"agingEnabled":false,"note":"Some details could not be read (PropertyNotFoundException)."}],"truncated":false},"error":null}`
	list := parseZoneList(t, out)
	if len(list.Zones) != 1 || list.Zones[0].Note == "" {
		t.Fatalf("want one zone with a note, got %+v", list.Zones)
	}
}
