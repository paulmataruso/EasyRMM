package settings

import (
	"encoding/json"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestLoggingSwitches(t *testing.T) {
	f := newFixture(t)
	if on, held := f.a.Switch(LogsCollectKey); on || held {
		t.Error("a switch the server never sent is held")
	}
	f.a.values = map[string]json.RawMessage{LogsCollectKey: json.RawMessage("1"), LogsConfigureKey: json.RawMessage("0")}
	if on, held := f.a.Switch(LogsCollectKey); !on || !held {
		t.Error("collect on")
	}
	if on, held := f.a.Switch(LogsConfigureKey); on || !held {
		t.Error("configure off")
	}
	if _, p := judgeInt(0, 1)(json.RawMessage("7")); p != agentproto.ProblemClamped {
		t.Error("a switch above 1 is brought to 1")
	}
}
