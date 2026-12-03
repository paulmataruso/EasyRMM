package assess

import (
	"sort"
	"strings"
	"testing"
)

func TestCatalogRequirementsAreInReadingOrder(t *testing.T) {
	ids := []string{"3.1.10", "3.1.2", "AC-17", "AC-2", "3.10.1", "3.1.1", "164.312(a)(1)", "AC-2", "GV.OC-02", "GV.OC-01"}
	sort.SliceStable(ids, func(i, j int) bool { return natLess(ids[i], ids[j]) })
	want := "3.1.1 3.1.2 3.1.10 3.10.1 164.312(a)(1) AC-2 AC-2 AC-17 GV.OC-01 GV.OC-02"
	if got := strings.Join(ids, " "); got != want {
		t.Errorf("got  %s\nwant %s", got, want)
	}
}
