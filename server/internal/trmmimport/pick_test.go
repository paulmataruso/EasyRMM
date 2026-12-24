package trmmimport

import "testing"

// A computer TRMM has now is the import's when its site is whole, or when it
// was picked and is in one of the import's sites.
func TestCovers(t *testing.T) {
	imp := &Import{Sites: []ChosenSite{{ID: 11, Agents: []string{"picked"}}, {ID: 12}}}
	for _, c := range []struct {
		site  int64
		agent string
		want  bool
	}{
		{12, "any", true}, {11, "picked", true}, {11, "other", false}, {12, "picked", true}, {21, "picked", false},
	} {
		if got := imp.covers(c.site, c.agent); got != c.want {
			t.Errorf("covers(%d, %q) = %v", c.site, c.agent, got)
		}
	}
}
