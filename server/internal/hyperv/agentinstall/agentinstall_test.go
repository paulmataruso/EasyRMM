package agentinstall

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestNewNeedsEveryDependency(t *testing.T) {
	if _, err := New(nil, nil, nil, nil, nil); err == nil {
		t.Fatal("a service without its dependencies was built")
	}
}

func TestNormGUID(t *testing.T) {
	id := uuid.NewString()
	for in, want := range map[string]bool{id: true, "{" + id + "}": true, strings.ToUpper(id): true, "": false, "nope": false, id + "x": false} {
		got, ok := normGUID(in)
		if ok != want || (ok && got != id) {
			t.Errorf("%q: %q %v", in, got, ok)
		}
	}
}

func TestUntrustedTextIsCutAndStripped(t *testing.T) {
	if got := cleanText("a\r\nb\x00c\x7fd", 100); got != "abcd" {
		t.Errorf("%q", got)
	}
	if got := cleanText(strings.Repeat("x", 500), 10); len(got) != 10 {
		t.Errorf("%d", len(got))
	}
	if got := cleanText("<img src=x onerror=alert(1)>", 100); got != "<img src=x onerror=alert(1)>" {
		t.Errorf("markup is text, left to the page to escape: %q", got)
	}
}

func TestStepsAndCodesAreMatchedAgainstFixedForms(t *testing.T) {
	for _, s := range []string{"folder", "cleanup_task", "script", "install_task", "token", "start", "reading_token", "downloading", "installing", "installed", "failed"} {
		if !knownStep(s) {
			t.Errorf("%s is a step", s)
		}
	}
	for _, s := range []string{"", "<b>", "Folder", "folder ", "start;DROP"} {
		if knownStep(s) {
			t.Errorf("%q is not a step", s)
		}
	}
	for code, want := range map[string]bool{"guest_no_route": true, "a": true, "": false, "A": false, "1x": false, "x;y": false, "<b>x</b>": false, strings.Repeat("a", 41): false} {
		if failureCode.MatchString(code) != want {
			t.Errorf("%q", code)
		}
	}
	if got := codeOf(apperr.Conflict("vm_busy", "x"), "fallback"); got != "vm_busy" {
		t.Errorf("%q", got)
	}
	if got := codeOf(errors.New("boom"), "fallback"); got != "fallback" {
		t.Errorf("%q", got)
	}
}

func TestOpenStatesAreTheContracts(t *testing.T) {
	for _, s := range hvaccess.InstallOpenStates {
		if !isOpen(s) {
			t.Errorf("%s is open", s)
		}
	}
	for _, s := range []string{"done", "failed", "canceled", "enrolled_unverified", ""} {
		if isOpen(s) {
			t.Errorf("%s is not open", s)
		}
	}
}

func TestOnlyARunningVMTakesAnInstall(t *testing.T) {
	for state, want := range map[string]string{"running": "", "running_critical": "", "paused": "vm_not_running", "off": "vm_not_running", "saved": "vm_not_running", "": "vm_not_running"} {
		if got := stateRefusal(state); got != want {
			t.Errorf("%s: %q", state, got)
		}
	}
}

func TestRefusalsUseTheContractsSentences(t *testing.T) {
	for _, code := range []string{"already_running", "guest_no_route", "agent_install_running", "install_failed", "vm_not_running"} {
		e := refusal(code)
		ae, ok := apperr.As(e)
		if !ok || ae.Code != code || ae.Message != hvaccess.Refusals[code] {
			t.Errorf("%s: %+v", code, ae)
		}
	}
	if ae, _ := apperr.As(refusal("nonsense")); ae.Code != "nonsense" || ae.Message == "" {
		t.Errorf("an unknown code still has words: %+v", ae)
	}
	e := refusalWith("already_installed", map[string]string{"device": "WEB-1"})
	if ae, _ := apperr.As(e); ae.Fields["device"] != "WEB-1" {
		t.Errorf("%+v", ae)
	}
}

func TestAccountIsChecked(t *testing.T) {
	good := Account{User: ".\\hvtest", Password: hvaccess.Secret("pw")}
	if err := validAccount(good); err != nil {
		t.Fatal(err)
	}
	for name, a := range map[string]Account{
		"no user":         {Password: hvaccess.Secret("pw")},
		"no password":     {User: "u"},
		"a NUL":           {User: "u", Password: hvaccess.Secret("a\x00b")},
		"a long password": {User: "u", Password: hvaccess.Secret(strings.Repeat("x", 1025))},
		"a long user":     {User: strings.Repeat("u", 256), Password: hvaccess.Secret("pw")},
		"a control char":  {User: "u\nv", Password: hvaccess.Secret("pw")},
	} {
		if validAccount(a) == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestInstallIDIsReadFromJobParameters(t *testing.T) {
	id := uuid.New()
	if got, ok := installIDOf([]byte(`{"installId":"` + id.String() + `","vmId":"x"}`)); !ok || got != id {
		t.Errorf("%v %v", got, ok)
	}
	for _, bad := range []string{``, `nope`, `{}`, `{"installId":"x"}`, `{"installId":5}`} {
		if _, ok := installIDOf([]byte(bad)); ok {
			t.Errorf("%q was read", bad)
		}
	}
}

func TestAddressesAreOnlyTheServersOwn(t *testing.T) {
	s := &Service{}
	if len(s.listAddresses()) != 0 {
		t.Fatal("a service with no addresses offers one")
	}
	s.SetAddresses(func() []Address {
		return []Address{{URL: "https://rmm.example.test"}, {URL: "http://plain.example.test"}, {URL: "https://a b"}, {URL: "https://10.0.0.5:8443", KeyPin: "ab"}}
	})
	got := s.listAddresses()
	if len(got) != 2 || got[0].URL != "https://rmm.example.test" || got[1].KeyPin != "ab" {
		t.Fatalf("%+v", got)
	}
	if a, err := s.address("https://10.0.0.5:8443"); err != nil || a.KeyPin != "ab" {
		t.Errorf("%+v %v", a, err)
	}
	if _, err := s.address("https://evil.example"); err == nil {
		t.Error("an address the server does not offer was accepted")
	}
}
