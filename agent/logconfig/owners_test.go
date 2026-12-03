package logconfig

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

// readerAnswering answers every audit subcategory and registry value with
// the result chosen by pick.
func readerAnswering(pick func(kind, id string) OwnerAnswer) OwnerReader {
	return func(_ context.Context, req OwnerRequest) (OwnerAnswers, error) {
		var a OwnerAnswers
		for _, g := range req.Audit {
			a.Audit = append(a.Audit, pick("audit", g))
		}
		for _, r := range req.Registry {
			a.Registry = append(a.Registry, pick("registry", r.Path))
		}
		return a, nil
	}
}

func TestOwnershipReaderLetsADomainMemberBeSetWhereNoOneOwns(t *testing.T) {
	f := newFake()
	w := newWin(t, f, Settings{})
	w.DomainJoined = func(context.Context) bool { return true }
	w.Owners = readerAnswering(func(kind, id string) OwnerAnswer {
		switch {
		case kind == "audit" && id == guidAsked("{0CCE9215-69AE-11D9-BED3-505054503030}"): // Logon
			return OwnerAnswer{Result: winpolicy.ResultOwner, Owner: winpolicy.OwnerGroupPolicy, Policy: "Default Domain Policy"}
		case kind == "audit" && id == guidAsked("{0CCE9217-69AE-11D9-BED3-505054503030}"): // Account Lockout
			return OwnerAnswer{Result: winpolicy.ResultCannotTell, Reasons: []string{winpolicy.ReasonMDM}}
		case kind == "registry" && strings.Contains(id, `Windows\PowerShell\ScriptBlockLogging`):
			return OwnerAnswer{Result: winpolicy.ResultOwner, Owner: winpolicy.OwnerGroupPolicy}
		}
		return OwnerAnswer{Result: winpolicy.ResultNone}
	})
	rep := w.Apply(context.Background())
	if got := status(rep, "audit.Logon"); got != StatusManaged {
		t.Errorf("Logon: %s, want managed", got)
	}
	if got := status(rep, "audit.Account Lockout"); got != StatusCheck {
		t.Errorf("Account Lockout: %s, want check only", got)
	}
	if got := status(rep, "audit.User Account Management"); got != StatusSet {
		t.Errorf("User Account Management has no owner and was %s, want set", got)
	}
	if f.audit["{0CCE9215-69AE-11D9-BED3-505054503030}"] != "" {
		t.Error("an owned subcategory was written")
	}
	if got := status(rep, "powershell.script-blocks"); got != StatusManaged {
		t.Errorf("script blocks: %s, want managed", got)
	}
	if got := status(rep, "powershell7.script-blocks"); got != StatusSet {
		t.Errorf("PowerShell 7 script blocks: %s, want set", got)
	}
}

func TestOwnershipReaderThatCannotRunLeavesDomainMembersCheckOnly(t *testing.T) {
	f := newFake()
	w := newWin(t, f, Settings{})
	w.DomainJoined = func(context.Context) bool { return true }
	w.Owners = func(context.Context, OwnerRequest) (OwnerAnswers, error) { return OwnerAnswers{}, ErrReaderCannotRun }
	rep := w.Apply(context.Background())
	if status(rep, "owners") != StatusCheck || status(rep, "audit.Logon") != StatusCheck || len(f.audit) != 0 {
		t.Errorf("a run without the reader wrote an audit policy: %v", f.audit)
	}
}

func TestPowerShellOwnerReaderStartsTheReaderAndParsesItsLine(t *testing.T) {
	var args []string
	var reqBody string
	run := func(_ context.Context, name string, a ...string) (string, error) {
		args = append([]string{name}, a...)
		b, _ := os.ReadFile(a[len(a)-1])
		reqBody = string(b)
		ans := OwnerAnswers{
			Registry: []OwnerAnswer{{Result: winpolicy.ResultNone}},
			Audit:    []OwnerAnswer{{Result: winpolicy.ResultOwner, Owner: winpolicy.OwnerGroupPolicy, Policy: "P"}},
		}
		j, _ := json.Marshal(ans)
		return "noise\n" + winpolicy.QueryResultPrefix + string(j) + "\n", nil
	}
	got, err := PowerShellOwnerReader(run, "powershell.exe")(context.Background(), OwnerRequest{
		Registry: []OwnerRegistry{{Path: `HKLM\SOFTWARE\X`, Name: "V"}}, Audit: []string{"0cce9215-69ae-11d9-bed3-505054503030"}})
	if err != nil {
		t.Fatal(err)
	}
	if got.Audit[0].Owner != winpolicy.OwnerGroupPolicy || got.Registry[0].Result != winpolicy.ResultNone {
		t.Errorf("answers: %+v", got)
	}
	if args[0] != "powershell.exe" || !strings.Contains(strings.Join(args, " "), "-ExecutionPolicy Bypass -File") || !strings.Contains(reqBody, `"HKLM\\SOFTWARE\\X"`) {
		t.Errorf("started as %v with request %s", args, reqBody)
	}
}

func TestParseOwnerAnswersRefusesWhatDoesNotFit(t *testing.T) {
	for name, out := range map[string]string{
		"no line":    "nothing",
		"damaged":    winpolicy.QueryResultPrefix + "{",
		"wrong size": winpolicy.QueryResultPrefix + `{"registry":[],"audit":[]}`,
	} {
		if _, err := parseOwnerAnswers(out, 1, 1); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	if _, err := PowerShellOwnerReader(func(context.Context, string, ...string) (string, error) {
		return "boom", errors.New("exit status 1")
	}, "p")(context.Background(), OwnerRequest{}); err == nil || !strings.Contains(err.Error(), "boom") {
		t.Errorf("a failing reader: %v", err)
	}
	if (OwnerAnswer{Result: winpolicy.ResultNone}).text() != "no owner" {
		t.Error("text")
	}
}
