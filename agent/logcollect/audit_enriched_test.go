package logcollect

import (
	"strings"
	"testing"
)

// auditd's enriched log format puts a GS (0x1d) between the raw fields and the
// interpreted ones. The separator is no part of a value: res was "1\x1dAUID=...".
func TestParseAuditEnrichedConfigChange(t *testing.T) {
	line := "type=CONFIG_CHANGE msg=audit(1764234000.123:789): auid=1000 ses=4 subj=unconfined op=add_rule key=\"easyrmm_exec\" list=4 res=1\x1dAUID=\"paul\" SUBJ=unconfined"
	e, ok := ParseAudit(line)
	if !ok {
		t.Fatal("not parsed")
	}
	want := map[string]string{"op": "add_rule", "key": "easyrmm_exec", "res": "1", "auid": "1000", "auid_name": "paul", "ses": "4"}
	for k, v := range want {
		if e.Fields[k] != v {
			t.Errorf("%s = %q, want %q", k, e.Fields[k], v)
		}
	}
	for k, v := range e.Fields {
		if strings.ContainsRune(v, 0x1d) {
			t.Errorf("field %s keeps the separator: %q", k, v)
		}
	}
	if strings.ContainsRune(e.Message, 0x1d) {
		t.Errorf("message keeps the separator: %q", e.Message)
	}
}
