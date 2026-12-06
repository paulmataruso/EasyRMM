package grouppolicy

import (
	"strings"
	"testing"
)

// The long tail of areas a report lists (ADR-0083 section 5, slice 6): what is read-only for good, what has a documented way that is not
// built here, and what the console edits (no note).
func TestLongTailClassification(t *testing.T) {
	for _, tc := range []struct {
		name, kind string
		noAPI      bool
		note       string // a word the note holds, or "" for an area with no note
	}{
		{"Software Installation", "SoftwareInstallationSettings", true, "Read-only here"},
		{"Wired Network (IEEE 802.3) Policies", "", true, "802.3"},
		{"Wireless Network (IEEE 802.11) Policies", "", true, "802.11"},
		{"IP Security", "IPsecurity", true, "pointer"},
		{"Public Key", "PublicKeySettings", true, "Certificates"},
		{"Network List Manager Policies", "", true, "Read-only here"},
		{"Internet Explorer Maintenance", "", true, "legacy"},
		{"Policy-based QoS", "", false, "NetQos"},
		// what the console edits has no note
		{"Registry", "RegistrySettings", false, ""},
		{"Security", "SecuritySettings", false, ""},
		{"Event Log", "", false, ""}, // GptTmpl.inf [System Log], [Security Log], [Application Log]: editable
		{"Scripts", "", false, ""},
		{"Windows Firewall with Advanced Security", "", false, ""},
		{"Drive Maps", "", false, ""},
		// built in ADR-0083 amendments 41 to 43
		{"Name Resolution Policy", "", false, ""},
		{"AppLocker", "", false, ""},
		{"Folder Redirection", "", false, ""},
	} {
		noAPI, note := classify(tc.name, tc.kind)
		if noAPI != tc.noAPI || (tc.note == "") != (note == "") || (tc.note != "" && !strings.Contains(note, tc.note)) {
			t.Errorf("%s: noAPI %v, note %q", tc.name, noAPI, note)
		}
	}
	// Every read-only area says so in the console's own words, and every other note says what is not built.
	for _, a := range LongTail {
		if a.NoAPI && !strings.Contains(a.Note, "Read-only here") {
			t.Errorf("%v: a read-only area must say so", a.Words)
		}
		if !a.NoAPI && !strings.Contains(a.Note, "Not editable here yet") {
			t.Errorf("%v: a note of an area with a supported way must say it is not built", a.Words)
		}
		if len(a.Words) == 0 {
			t.Error("an area with no words")
		}
	}
}
