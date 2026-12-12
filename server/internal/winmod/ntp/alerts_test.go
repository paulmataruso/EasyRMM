package ntp

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func kind(t *testing.T, name string) monitoring.ModuleKind {
	t.Helper()
	for _, k := range AlertKinds().Kinds {
		if k.Name == name {
			return k
		}
	}
	t.Fatalf("no kind %s", name)
	return monitoring.ModuleKind{}
}

func eval(t *testing.T, name, data string, threshold *int) (monitoring.Verdict, error) {
	t.Helper()
	return kind(t, name).Eval(json.RawMessage(data), threshold)
}

func ip(n int) *int { return &n }

func TestRegisters(t *testing.T) {
	if err := monitoring.RegisterModuleAlerts(AlertKinds()); err != nil {
		t.Fatal(err)
	}
	if _, ok := monitoring.ModuleKindOf(KindClockDrift); !ok {
		t.Error("clock drift is not registered")
	}
}

func TestClockDrift(t *testing.T) {
	v, err := eval(t, KindClockDrift, `{"service":{"state":"Running","offsetMs":-12500}}`, ip(10))
	if err != nil || !v.Holds || v.Value != 12.5 || !strings.Contains(v.Detail, "12.5 seconds away from") {
		t.Fatalf("12.5 s: %+v, %v", v, err)
	}
	if v, _ := eval(t, KindClockDrift, `{"service":{"offsetMs":9999}}`, ip(10)); v.Holds {
		t.Errorf("under the threshold: %+v", v)
	}
	if v, _ := eval(t, KindClockDrift, `{"service":{"offsetMs":10000}}`, ip(10)); !v.Holds || v.Value != 10 {
		t.Errorf("at the threshold: %+v", v)
	}
	for name, data := range map[string]string{"no offset": `{"service":{"state":"Running","offsetMs":null}}`, "not json": `[`} {
		if _, err := eval(t, KindClockDrift, data, ip(10)); !errors.Is(err, monitoring.ErrUnknown) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, err := eval(t, KindClockDrift, `{"service":{"offsetMs":5}}`, nil); !errors.Is(err, monitoring.ErrUnknown) {
		t.Errorf("no threshold: %v", err)
	}
}

func TestNotSynced(t *testing.T) {
	for _, c := range []struct {
		name, data string
		holds      bool
		says       string
	}{
		{"stopped", `{"service":{"state":"Stopped"}}`, true, "is stopped"},
		{"not installed", `{"service":{"state":"NotInstalled"}}`, true, "not installed"},
		{"no source", `{"service":{"state":"Running","source":""}}`, true, "no time source"},
		{"cmos", `{"service":{"state":"Running","source":"Local CMOS Clock"}}`, true, "follows no source"},
		{"free running", `{"service":{"state":"Running","source":"Free-running System Clock"}}`, true, "follows no source"},
		{"synced", `{"service":{"state":"Running","source":"time.windows.com,0x9"}}`, false, ""},
		{"unknown state", `{"service":{"state":"Unknown"}}`, false, ""},
	} {
		v, err := eval(t, KindNotSynced, c.data, nil)
		if err != nil || v.Holds != c.holds || !strings.Contains(v.Detail, c.says) {
			t.Errorf("%s: %+v, %v", c.name, v, err)
		}
	}
	if _, err := eval(t, KindNotSynced, `{`, nil); !errors.Is(err, monitoring.ErrUnknown) {
		t.Errorf("not json: %v", err)
	}
	if !kind(t, KindNotSynced).Grace {
		t.Error("not synced has no grace")
	}
}

func TestServerList(t *testing.T) {
	for _, ok := range []string{"time.windows.com", "time.windows.com,0x9", "a.example b.example,0x8", "10.0.0.5", "pool-1.ntp.org"} {
		if !ServerList.MatchString(ok) {
			t.Errorf("%q refused", ok)
		}
	}
	for _, bad := range []string{"", " a", "a ", "a  b", "-a", "a;calc", "a b\nc", "$(x)", "a,0xZZ", "a,b", "a/b", "[::1]"} {
		if ServerList.MatchString(bad) {
			t.Errorf("%q accepted", bad)
		}
	}
}

func TestDomainGuard(t *testing.T) {
	for _, c := range []struct {
		d    Domain
		want bool
	}{
		{Domain{}, false},
		{Domain{Joined: true, Role: 3}, true},
		{Domain{Joined: true, Role: 5}, true},
		{Domain{Joined: true, Role: 5, IsPDC: true}, false},
	} {
		if c.d.Guarded() != c.want {
			t.Errorf("%+v guarded = %v", c.d, !c.want)
		}
	}
}

// The module's actions pass the catalog's own checks (the server refuses to start with one that does not).
func TestCatalog(t *testing.T) {
	if _, err := winmod.NewCatalog(Actions()...); err != nil {
		t.Fatal(err)
	}
}

func action(t *testing.T, name string) winmod.Action {
	t.Helper()
	for _, a := range Actions() {
		if a.Name == name {
			return a
		}
	}
	t.Fatalf("no action %s", name)
	return winmod.Action{}
}

// The parameters the fleet policy sends are ones the actions take.
func TestPolicyParameters(t *testing.T) {
	set := action(t, "ntp.set_ntp_server")
	for _, ok := range []string{
		`{"server":"a.example,0x9 b.example,0x9","syncType":"NTP","confirmDomain":true}`,
		`{"server":"a.example,0x9","syncType":"NTP","confirmDomain":false}`,
		`{"server":"time.windows.com"}`,
	} {
		if _, err := set.Validate(json.RawMessage(ok)); err != nil {
			t.Errorf("%s: %v", ok, err)
		}
	}
	for _, bad := range []string{
		`{"server":"a;calc"}`, `{"server":""}`, `{"server":"a.example","confirmDomain":"yes"}`, `{"server":"a.example","syncType":"X"}`, `{"server":"a.example","extra":1}`,
	} {
		if _, err := set.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s accepted", bad)
		}
	}
	if _, err := action(t, "ntp.set_timezone").Validate(json.RawMessage(`{"timezoneId":"Eastern Standard Time"}`)); err != nil {
		t.Error(err)
	}
}
