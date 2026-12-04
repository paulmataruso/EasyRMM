package jobs

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// TestNotRegistryRunEveryKind: the registry result route answers for the registry kinds only; every other kind
// gets a typed 409 that names the route that does answer for it.
func TestNotRegistryRunEveryKind(t *testing.T) {
	want := map[string]string{ // kind -> route named, "" for a registry kind
		KindRegistryQuery: "", KindRegistryChange: "",
		KindEventlogQuery: "/eventlog", KindEventlogManage: "/eventlog",
		KindScript: "/output", KindSoftware: "/output", KindHardening: "/output", KindMaintenance: "/output", KindWinmod: "/output",
	}
	for kind := range Kinds {
		route, ok := want[kind]
		if !ok {
			route = "/output" // any other kind has output only
		}
		err := notRegistryRun(kind)
		if route == "" {
			if err != nil {
				t.Errorf("%s: %v", kind, err)
			}
			continue
		}
		x, isErr := apperr.As(err)
		if !isErr || x.Kind != apperr.KindConflict || x.Code != "result_wrong_route" || !strings.Contains(x.Message, route) {
			t.Errorf("%s: want a conflict naming %s, got %v", kind, route, err)
		}
	}
	for kind := range want {
		if _, ok := Kinds[kind]; !ok {
			t.Errorf("%s is not a kind", kind)
		}
	}
}
