//go:build linux

package sshmgr

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

// The contract between the agent, the server and the console (ADR-0102). testdata/sshcontract at the repository root
// holds what this agent printed on a real Linux computer (the data of each result line); the server's tests decode the
// same files with its result types and the console's tests build its requests from them. Here the agent's answers are
// held to the files: an answer may not carry a field (at any depth) that the real answer, which the server accepted,
// does not have.

const contractDir = "../../testdata/sshcontract"

// paths lists the key paths of a JSON value: "users[].keys[].id". An array adds its elements' paths; an empty array
// adds none.
func paths(v any, prefix string, out map[string]bool) {
	switch x := v.(type) {
	case map[string]any:
		for k, e := range x {
			p := k
			if prefix != "" {
				p = prefix + "." + k
			}
			out[p] = true
			paths(e, p, out)
		}
	case []any:
		for _, e := range x {
			paths(e, prefix+"[]", out)
		}
	}
}

func jsonPaths(t *testing.T, raw []byte) map[string]bool {
	t.Helper()
	var v any
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatalf("not JSON: %v: %s", err, raw)
	}
	out := map[string]bool{}
	paths(v, "", out)
	return out
}

func fixtureOf(t *testing.T, action string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(contractDir, action+".json"))
	if err != nil {
		t.Fatalf("fixture %s: %v", action, err)
	}
	return b
}

// sameShape fails for each path the answer has and the real answer has not.
func sameShape(t *testing.T, action string, answer []byte) {
	t.Helper()
	want, got := jsonPaths(t, fixtureOf(t, action)), jsonPaths(t, answer)
	var extra []string
	for p := range got {
		if !want[p] {
			extra = append(extra, p)
		}
	}
	sort.Strings(extra)
	if len(extra) > 0 {
		t.Errorf("%s: the answer has fields the server's result does not: %s\nanswer: %s", action, strings.Join(extra, ", "), answer)
	}
}

func TestAnswersHaveTheServersShape(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	org := newOrgKey(t)
	type call struct {
		action string
		params string
	}
	calls := []call{
		{"status", `{"action":"status"}`},
		{"users", `{"action":"users"}`},
		{"config_preview", `{"action":"config_preview","opId":"` + op1 + `","loginGraceTime":90,"windowSeconds":300}`},
		{"config_apply", `{"action":"config_apply","opId":"` + op1 + `","computer":"x","loginGraceTime":90,"windowSeconds":300}`},
		{"change_status", `{"action":"change_status","opId":"` + op1 + `"}`},
		{"change_keep", `{"action":"change_keep","opId":"` + op1 + `"}`},
		{"userkey_generate", fmt.Sprintf(`{"action":"userkey_generate","user":"alice","backup":true,"_credentialKey":%s}`, org.json)},
		{"userkey_backup", fmt.Sprintf(`{"action":"userkey_backup","user":"alice","name":"id_ed25519","_credentialKey":%s}`, org.json)},
	}
	for _, k := range calls {
		ok, data, ec, line := c.call(k.params)
		if !ok {
			t.Errorf("%s: %s: %s", k.action, ec, line)
			continue
		}
		sameShape(t, k.action, data)
	}
}

// The catalog's settings become the keywords the agent's checks know, whatever their type or list form.
func TestCatalogSettingsReachTheAgent(t *testing.T) {
	raw, err := fromWire("config_apply", []byte(`{"action":"config_apply","opId":"x","computer":"web01","ports":"22,2222","loginGraceTime":90,"allowUsers":"alice bob@10.0.0.*","logLevel":"default","listenAddress":""}`))
	if err != nil {
		t.Fatal(err)
	}
	var p configParams
	if err := Decode(raw, &p); err != nil {
		t.Fatalf("the agent does not take what the server sends: %v", err)
	}
	want := map[string][]string{"Port": {"22", "2222"}, "LoginGraceTime": {"90"}, "AllowUsers": {"alice", "bob@10.0.0.*"}, "LogLevel": {}, "ListenAddress": {}}
	if len(p.Settings) != len(want) {
		t.Fatalf("settings %v", p.Settings)
	}
	for k, v := range want {
		if strings.Join(p.Settings[k], ",") != strings.Join(v, ",") {
			t.Errorf("%s = %v, want %v", k, p.Settings[k], v)
		}
	}
	// Every setting of the catalog is one the agent can change, and every one it can change is in the catalog.
	for name, kw := range catalogSettings {
		if _, ok := settings[strings.ToLower(kw)]; !ok {
			t.Errorf("the catalog's %s (%s) is not a setting the agent changes", name, kw)
		}
	}
	if len(catalogSettings) != len(settings) {
		t.Errorf("the catalog has %d settings, the agent %d", len(catalogSettings), len(settings))
	}
	if _, err := fromWire("config_apply", []byte(`{"action":"config_apply","settings":{"Port":["22"]}}`)); err == nil {
		t.Error("the agent's own settings form must not come in from the server")
	}
}

// The parameters of the other actions pass through with only the server's own words taken out.
func TestOtherParametersPassThrough(t *testing.T) {
	for action, c := range map[string]struct{ in, want string }{
		"hostkey_restore":    {`{"action":"hostkey_restore","opId":"o","computer":"web01","keyId":"k","path":"/p"}`, `{"action":"hostkey_restore","opId":"o","path":"/p"}`},
		"userkey_restore":    {`{"action":"userkey_restore","user":"a","keyId":"k"}`, `{"action":"userkey_restore","user":"a"}`},
		"authkey_remove":     {`{"action":"authkey_remove","user":"a","keyId":"k"}`, `{"action":"authkey_remove","keyId":"k","user":"a"}`},
		"service_restart":    {`{"action":"service_restart","computer":"web01"}`, `{"action":"service_restart"}`},
		"hostkey_regenerate": {`{"action":"hostkey_regenerate","opId":"o","computer":"web01","path":"/p"}`, `{"action":"hostkey_regenerate","opId":"o","path":"/p"}`},
	} {
		got, err := fromWire(action, []byte(c.in))
		if err != nil {
			t.Fatal(err)
		}
		if string(got) != c.want {
			t.Errorf("%s: %s, want %s", action, got, c.want)
		}
	}
}
