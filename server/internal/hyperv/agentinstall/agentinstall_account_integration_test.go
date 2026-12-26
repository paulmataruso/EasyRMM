//go:build integration

package agentinstall

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// savedAccount stands in for the saved-account store's resolver.
type savedAccount struct {
	acct  Account
	ok    bool
	err   error
	calls int
	host  uuid.UUID
	vm    string
}

func (r *savedAccount) ResolveGuestAccount(_ context.Context, _ access.Caller, q ResolveRequest) (Account, bool, error) {
	r.calls++
	r.host, r.vm = q.Host, q.VMID
	a := r.acct
	a.Password = append(hvaccess.Secret(nil), r.acct.Password...)
	return a, r.ok, r.err
}

func TestNoAccountTypedAndNoneSavedAsksOnce(t *testing.T) {
	f := newFix(t)
	in := CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL}
	if _, err := f.svc.Check(f.ctx, f.admin, in); code(err) != "account_needed" {
		t.Fatalf("no resolver: %v", err)
	}
	r := &savedAccount{}
	f.svc.SetResolver(r)
	if _, err := f.svc.Check(f.ctx, f.admin, in); code(err) != "account_needed" || r.calls != 1 {
		t.Fatalf("nothing saved: %v (%d calls)", err, r.calls)
	}
	req := f.request(f.green(f.host, f.vm))
	req.Account = Account{}
	if _, err := f.svc.Install(f.ctx, f.admin, req); code(err) != "account_needed" {
		t.Fatalf("install: %v", err)
	}
	if f.jobs.count(actionPreflight) != 0 || f.jobs.count(actionStart) != 0 || f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 {
		t.Fatal("a job or a token was made with no account")
	}
	r.err = errors.New("store down")
	if _, err := f.svc.Check(f.ctx, f.admin, in); err == nil {
		t.Fatal("a failing resolver was ignored")
	}
}

func TestSavedAccountIsUsedForTheCheckAndTheInstall(t *testing.T) {
	f := newFix(t)
	r := &savedAccount{ok: true, acct: Account{User: ".\\saved", Password: hvaccess.Secret("saved-pw-1")}}
	f.svc.SetResolver(r)
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL}); err != nil {
		t.Fatal(err)
	}
	if r.host != f.host || r.vm != f.vm {
		t.Fatalf("the resolver was asked about %v %v", r.host, r.vm)
	}
	if c := f.jobs.last(actionPreflight); c == nil || c.params["guestUser"] != ".\\saved" || c.params["guestPassword"] != "saved-pw-1" {
		t.Fatalf("%+v", c)
	}
	req := f.request(f.green(f.host, f.vm))
	req.Account = Account{}
	if _, err := f.svc.Install(f.ctx, f.admin, req); err != nil {
		t.Fatal(err)
	}
	if c := f.jobs.last(actionStart); c == nil || c.params["guestUser"] != ".\\saved" || c.params["guestPassword"] != "saved-pw-1" {
		t.Fatalf("%+v", c)
	}
	// the password is not in the install, the audit log or the token's name
	if f.count(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%saved-pw-1%'`) != 0 || f.count(`SELECT count(*) FROM hyperv_agent_installs WHERE detail::text LIKE '%saved-pw-1%'`) != 0 {
		t.Fatal("the saved password leaked")
	}
}

func TestATypedAccountIsNotReplacedBySavedOne(t *testing.T) {
	f := newFix(t)
	r := &savedAccount{ok: true, acct: Account{User: ".\\saved", Password: hvaccess.Secret("saved-pw-1")}}
	f.svc.SetResolver(r)
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, Account: Account{User: "typed", Password: hvaccess.Secret("typed-pw")}}); err != nil {
		t.Fatal(err)
	}
	if c := f.jobs.last(actionPreflight); r.calls != 0 || c == nil || c.params["guestUser"] != "typed" {
		t.Fatalf("%d resolver calls, %+v", r.calls, c)
	}
}

// A check that failed leaves an audit row with the step, the code and the address, whether or not an install follows. A green one leaves none.
func TestEveryFailedCheckIsAudited(t *testing.T) {
	f := newFix(t)
	record := func(action string, ok bool, data any, errCode string) {
		t.Helper()
		params, _ := json.Marshal(map[string]any{"vmId": f.vm, "serverUrl": serverURL})
		raw, _ := json.Marshal(data)
		err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return f.svc.OnResult(f.ctx, tx, ResultEvent{Action: action, Device: f.host, Org: f.org, Site: f.site1, OK: ok, Data: raw, ErrCode: errCode, Params: params})
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	const q = `SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_check_failed'`
	record(actionPreflight, true, map[string]any{"ok": true, "step": "checked", "vmId": f.vm, "os": "windows"}, "")
	if f.count(q) != 0 {
		t.Fatal("a green check was audited as a failure")
	}
	record(actionPreflight, true, map[string]any{"ok": false, "step": "checking_route", "code": "guest_no_route", "address": "rmm.example.test:443", "vmId": f.vm, "os": "windows"}, "")
	record(actionSSHPreflight, false, nil, "guest_auth_failed")
	record(actionPreflight, false, nil, "NOT a code\nwith a line break")
	if got := f.count(q); got != 3 {
		t.Fatalf("%d rows, want 3", got)
	}
	d := f.text(`SELECT details::text FROM audit_log WHERE action = 'hyperv.agent_install_check_failed' ORDER BY id LIMIT 1`)
	for _, want := range []string{`"step": "checking_route"`, `"code": "guest_no_route"`, `"address": "rmm.example.test:443"`, f.vm} {
		if !strings.Contains(strings.ReplaceAll(d, `":"`, `": "`), want) {
			t.Errorf("the row lacks %s: %s", want, d)
		}
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_check_failed' AND details->>'code' = 'check_failed' AND details->>'os' = 'windows'`) != 1 {
		t.Error("a malformed code was not replaced")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_check_failed' AND details->>'os' = 'linux' AND details->>'code' = 'guest_auth_failed'`) != 1 {
		t.Error("the Linux check's failure was not recorded")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_check_failed' AND organization_id = $1`, f.org) != 3 {
		t.Error("the rows are not on the host's organization")
	}
}

// storedAD stands in for the keystore's Active Directory account.
type storedAD struct {
	set       bool
	err       error
	org, site uuid.UUID
	details   map[string]any
	calls     int
}

func (s *storedAD) OpenADAccount(_ context.Context, org uuid.UUID, site *uuid.UUID, purpose string, details map[string]any) (*keystore.JobSecret, error) {
	s.calls++
	s.org, s.site, s.details = org, *site, details
	if s.err != nil || !s.set {
		return nil, s.err
	}
	return &keystore.JobSecret{Username: `CORP\svc`, Secret: []byte("domain-pw-1")}, nil
}

// The Active Directory account goes into a Windows guest only when asked for, on its own, and is the host's site's.
func TestTheActiveDirectoryAccountIsUsedOnlyWhenAsked(t *testing.T) {
	f := newFix(t)
	in := CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, Account: Account{UseAD: true}}
	if _, err := f.svc.Check(f.ctx, f.admin, in); code(err) != "keystore_unavailable" {
		t.Fatalf("no keystore: %v", err)
	}
	ad := &storedAD{}
	f.svc.SetADAccounts(ad)
	if _, err := f.svc.Check(f.ctx, f.admin, in); code(err) != "no_ad_account" {
		t.Fatalf("none set: %v", err)
	}
	ad.err = errors.New("sealed")
	if _, err := f.svc.Check(f.ctx, f.admin, in); err == nil {
		t.Fatal("a failing keystore was ignored")
	}
	ad.set, ad.err = true, nil
	calls := ad.calls
	for _, bad := range []CheckInput{
		{Host: f.host, VMID: f.vm, ServerURL: serverURL, Account: Account{UseAD: true, User: "typed", Password: hvaccess.Secret("x")}},
		{Host: f.host, VMID: f.vm, ServerURL: serverURL, OS: hvaccess.GuestOSLinux, Account: Account{UseAD: true}, SSH: &SSH{}},
	} {
		if _, err := f.svc.Check(f.ctx, f.admin, bad); err == nil {
			t.Fatalf("accepted %+v", bad)
		}
	}
	if ad.calls != calls {
		t.Fatal("the account was opened for a refused request")
	}
	if _, err := f.svc.Check(f.ctx, f.admin, in); err != nil {
		t.Fatal(err)
	}
	if ad.org != f.org || ad.site != f.site1 || ad.details["vmId"] != f.vm || ad.details["requestedBy"] == nil {
		t.Fatalf("asked for %v %v %v", ad.org, ad.site, ad.details)
	}
	if c := f.jobs.last(actionPreflight); c == nil || c.params["guestUser"] != `CORP\svc` || c.params["guestPassword"] != "domain-pw-1" {
		t.Fatalf("%+v", c)
	}
	req := f.request(f.green(f.host, f.vm))
	req.Account = Account{UseAD: true}
	if _, err := f.svc.Install(f.ctx, f.admin, req); err != nil {
		t.Fatal(err)
	}
	if c := f.jobs.last(actionStart); c == nil || c.params["guestPassword"] != "domain-pw-1" {
		t.Fatalf("%+v", c)
	}
}
