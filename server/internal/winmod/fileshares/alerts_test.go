package fileshares

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

func TestAlertKindsRegisterAndJudge(t *testing.T) {
	m := AlertKinds()
	if err := monitoring.RegisterModuleAlerts(m); err != nil {
		t.Fatal(err)
	}
	if len(m.Kinds) != 3 || len(m.Defaults) != 3 {
		t.Fatalf("%d kinds, %d defaults", len(m.Kinds), len(m.Defaults))
	}
	for _, d := range m.Defaults {
		if d.Enabled {
			t.Errorf("%s starts on: these are routine on a busy estate", d.Key)
		}
	}
	eval := func(kind, data string, th *int) monitoring.Verdict {
		for _, k := range m.Kinds {
			if k.Name == kind {
				v, err := k.Eval([]byte(data), th)
				if err != nil {
					t.Fatal(err)
				}
				return v
			}
		}
		t.Fatalf("no kind %s", kind)
		return monitoring.Verdict{}
	}
	if v := eval(KindShareChanged, `{"windowHours":2,"available":true,"counts":{"5142":0,"5143":1,"5144":0}}`, nil); !v.Holds {
		t.Error("a modified share did not hold")
	}
	if v := eval(KindShareChanged, `{"windowHours":2,"available":true,"counts":{"5142":0,"5143":0,"5144":0}}`, nil); v.Holds {
		t.Error("no events held")
	}
	if v := eval(KindShareChanged, `{"windowHours":2,"available":false,"counts":{}}`, nil); !v.NotApplicable {
		t.Error("an audit that is off was judged")
	}
	ninety := 90
	q := `{"quotas":[{"path":"D:\\a","sizeBytes":100,"usageBytes":95,"percentUsed":95,"soft":false,"disabled":false,"template":""},` +
		`{"path":"D:\\b","sizeBytes":100,"usageBytes":99,"percentUsed":99,"soft":true,"disabled":false,"template":""},` +
		`{"path":"D:\\c","sizeBytes":100,"usageBytes":50,"percentUsed":50,"soft":false,"disabled":false,"template":""}]}`
	if v := eval(KindQuotaHigh, q, &ninety); !v.Holds || v.Value != 95 {
		t.Errorf("one hard quota over 90%%: %+v", v)
	}
	hundred := 100
	if v := eval(KindQuotaHigh, q, &hundred); v.Holds {
		t.Errorf("nothing is at 100%%: %+v", v)
	}
}
