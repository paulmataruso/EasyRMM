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

func TestLogSourcesIsADocument(t *testing.T) {
	f := newFixture(t)
	good := json.RawMessage(`{"sources":{"windows.wmi":{"enabled":false}},"custom":[{"name":"custom.a","unit":"a.service"}]}`)
	if v, p := judgeLogSources(good); p != "" || string(v) != string(good) {
		t.Errorf("a good document: %s %q", v, p)
	}
	if v, p := judgeLogSources(json.RawMessage(`{"custom":[{"name":"x"}]}`)); p != agentproto.ProblemInvalid || v != nil {
		t.Errorf("a bad document: %s %q", v, p)
	}
	if _, ok := f.a.Raw(LogsSourcesKey); ok {
		t.Error("a document the server never sent is held")
	}
	f.a.values = map[string]json.RawMessage{LogsSourcesKey: good}
	if raw, ok := f.a.Raw(LogsSourcesKey); !ok || string(raw) != string(good) {
		t.Errorf("Raw: %s %v", raw, ok)
	}
}
