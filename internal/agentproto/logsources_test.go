package agentproto

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func TestParseLogSources(t *testing.T) {
	ok := `{"sources":{"windows.security":{"include":["4663"],"exclude":["4672"],"minLevel":"warn","priority":true},
		"windows.wmi":{"enabled":false},"windows.hyperv":{"minLevel":"error"}},
		"custom":[{"name":"custom.backup","channel":"Veeam Backup","include":["190"],"sensitiveFields":["JobName"]},
		{"name":"custom.app","unit":"myapp.service","minLevel":"error"},{"name":"custom.cron","identifier":"CRON"}]}`
	v, err := ParseLogSources(json.RawMessage(ok))
	if err != nil || len(v.Custom) != 3 || v.Sources["windows.wmi"].Enabled == nil || *v.Sources["windows.wmi"].Enabled {
		t.Fatalf("a good value: %+v %v", v, err)
	}
	many := make([]string, 0, 11)
	for i := range 11 {
		many = append(many, fmt.Sprintf(`{"name":"custom.s%d","unit":"u%d"}`, i, i))
	}
	for want, in := range map[string]string{
		"empty":            ``,
		"not a source":     `{"sources":{"windows.nothing":{}}}`,
		"unknown field":    `{"extra":1}`,
		"two documents":    `{} {}`,
		"bad level":        `{"sources":{"linux.auth":{"minLevel":"loud"}}}`,
		"bad code":         `{"sources":{"linux.auth":{"include":["a b"]}}}`,
		"at most 10":       `{"custom":[` + strings.Join(many, ",") + `]}`,
		"name":             `{"custom":[{"name":"Bad Name","unit":"x"}]}`,
		"twice":            `{"custom":[{"name":"custom.a","unit":"x"},{"name":"custom.a","unit":"y"}]}`,
		"channel or unit":  `{"custom":[{"name":"custom.a","channel":"C","unit":"x"}]}`,
		"needs":            `{"custom":[{"name":"custom.a"}]}`,
		"channel name":     `{"custom":[{"name":"custom.a","channel":"a;b"}]}`,
		"unit name":        `{"custom":[{"name":"custom.a","unit":"a b"}]}`,
		"syslog":           `{"custom":[{"name":"custom.a","identifier":"a b"}]}`,
		"field name":       `{"custom":[{"name":"custom.a","unit":"x","sensitiveFields":["a b"]}]}`,
		"tuning on custom": `{"custom":[{"name":"custom.a","unit":"x","minLevel":"x"}]}`,
	} {
		if _, err := ParseLogSources(json.RawMessage(in)); err == nil {
			t.Errorf("%s was accepted", want)
		}
	}
}
