package jobs

import (
	"regexp"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/office"
)

// The device script repeats the GVLK table (it takes nothing for configuration.xml
// from outside its own lists); it must equal office.GVLKs, which cites Microsoft Learn.
func TestOfficeScriptGVLKTableMatchesOfficePackage(t *testing.T) {
	text := strings.ReplaceAll(officeActivate, "\r\n", "\n")
	i := strings.Index(text, "$script:Gvlk = @{")
	if i < 0 {
		t.Fatal("office-activate.ps1 has no $script:Gvlk table")
	}
	block := text[i : i+strings.Index(text[i:], "\n}\n")]
	got := map[string]string{}
	for _, m := range regexp.MustCompile(`'([A-Za-z0-9]+)' = '([A-Z0-9-]+)'`).FindAllStringSubmatch(block, -1) {
		got[m[1]] = m[2]
	}
	if len(got) != len(office.GVLKs) {
		t.Errorf("script has %d keys, office.GVLKs has %d", len(got), len(office.GVLKs))
	}
	for id, key := range office.GVLKs {
		if got[id] != key {
			t.Errorf("%s: script has %q, office.GVLKs has %q", id, got[id], key)
		}
	}
}
