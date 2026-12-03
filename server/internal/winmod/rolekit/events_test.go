package rolekit

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

func TestEventKind(t *testing.T) {
	k := EventKind(modules.DNS, "dns_x", "X", "dns.audit_events", "thing(s)", "1", "2")
	eval := func(data string) (monitoring.Verdict, error) { return k.Eval([]byte(data), nil) }
	v, err := eval(`{"windowHours":2,"available":true,"counts":{"1":1,"2":2,"3":9}}`)
	if err != nil || !v.Holds || v.Value != 3 || v.Detail != "3 thing(s) in the last 2 hours." {
		t.Errorf("counts of its own IDs: %+v %v", v, err)
	}
	if v, _ := eval(`{"windowHours":2,"available":true,"counts":{"3":9}}`); v.Holds {
		t.Error("another ID held")
	}
	if v, _ := eval(`{"windowHours":2,"available":false,"counts":{}}`); !v.NotApplicable || v.Holds {
		t.Error("a log that is off was judged")
	}
	if _, err := eval(`not json`); err == nil {
		t.Error("garbage was judged")
	}
	d := EventDefault("key", "Name", "dns_x", "why", monitoring.SeverityWarning, false)
	if d.Key != "key" || d.Enabled || d.Kind != "dns_x" {
		t.Errorf("%+v", d)
	}
}
