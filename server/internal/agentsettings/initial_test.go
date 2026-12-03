package agentsettings

import "testing"

func TestParseLogsInitial(t *testing.T) {
	for in, want := range map[string]struct {
		v   LogsInitial
		set bool
	}{
		"":                      {},
		"none":                  {set: true},
		"collect":               {LogsInitial{Collect: true}, true},
		"configure":             {LogsInitial{Configure: true}, true},
		"collect,configure":     {LogsInitial{true, true}, true},
		" Configure , COLLECT ": {LogsInitial{true, true}, true},
	} {
		v, set, err := ParseLogsInitial(in)
		if err != nil || v != want.v || set != want.set {
			t.Errorf("%q: %+v %v %v, want %+v %v", in, v, set, err, want.v, want.set)
		}
	}
	if _, _, err := ParseLogsInitial("collect,everything"); err == nil {
		t.Error("an unknown word was accepted")
	}
}
