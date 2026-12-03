package agentsettings

import (
	"encoding/json"
	"testing"
)

func TestLogSourcesIsADocumentKey(t *testing.T) {
	k, ok := Lookup(LogsSourcesKey)
	if !ok || !k.JSON {
		t.Fatal("logs.sources is not a document key")
	}
	good := json.RawMessage(` { "custom": [ {"name": "custom.a", "unit": "a.service"} ] } `)
	v, err := k.Check(good, Limits{})
	if err != nil || string(v) != `{"custom":[{"name":"custom.a","unit":"a.service"}]}` {
		t.Errorf("a good document: %s %v", v, err)
	}
	if _, err := k.Check(json.RawMessage(`7`), Limits{}); err == nil {
		t.Error("a number was accepted")
	}
	if _, err := k.Check(json.RawMessage(`{"custom":[{"name":"x"}]}`), Limits{}); err == nil {
		t.Error("a bad custom source was accepted")
	}
	// With nothing set, nothing is in effect: the agent's built-in behaviour.
	if e := k.Resolve(nil, Limits{}); e.Value != nil {
		t.Errorf("an unset document key has a value: %s", e.Value)
	}
	rows := []Row{{Scope: ScopePlatform, Value: json.RawMessage(`{"sources":{"windows.wmi":{"enabled":false}}}`)}}
	if e := k.Resolve(rows, Limits{}); string(e.Value) != string(rows[0].Value) || e.From == nil {
		t.Errorf("platform value: %+v", e)
	}
	rows = append(rows, Row{Scope: ScopeOrganization, Value: json.RawMessage(`{"custom":[{"name":"custom.a","unit":"a.service"}]}`)})
	if e := k.Resolve(rows, Limits{}); string(e.Value) != string(rows[1].Value) {
		t.Errorf("a lower scope replaces the document whole: %s", e.Value)
	}
	for _, e := range Keys() {
		if e.Key == LogsSourcesKey && e.Type != "json" {
			t.Errorf("the catalog says %s", e.Type)
		}
	}
}
