//go:build integration

package keystore_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/activedirectory"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/adaccount"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/backup"
)

const (
	adOrgPassword  = "Org-Domain-Marker-41!"
	adSitePassword = "Site-Domain-Marker-42!"
	adGroup        = "S-1-5-21-1004336348-1177238915-682003330-1104"
)

type stepAlways struct{}

func (stepAlways) VerifyStepUp(context.Context) error { return nil }

// The account: who may set it and with what, one for each level, the site's in
// place of the organization's, never another organization's.
func TestADAccountCard(t *testing.T) {
	r := readFx(t)
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	ro, roctx := r.person("ro@example.com", rbac.RoleReadOnly)
	uid := actx.Value(ctxUser{}).(uuid.UUID)
	in := keystore.ADAccountInput{Username: `CORP\svc-rmm`, Secret: adOrgPassword}

	_, err := r.svc.SetADAccount(actx, admin, "organization", r.acme, in)
	if err == nil {
		t.Fatal("set without a step-up")
	}
	r.step.set(uid, true)
	_, err = r.svc.SetADAccount(roctx, ro, "organization", r.acme, in)
	wantErrKind(t, err, apperr.KindForbidden, "read-only set")
	for _, name := range []string{"svc", "@corp.test", `CORP\`, "svc@corp", ""} {
		if _, err := r.svc.SetADAccount(actx, admin, "organization", r.acme, keystore.ADAccountInput{Username: name, Secret: "x"}); err == nil {
			t.Errorf("accepted the user name %q", name)
		}
	}
	for _, secret := range []string{"", strings.Repeat("x", 257), "two\nlines"} {
		if _, err := r.svc.SetADAccount(actx, admin, "organization", r.acme, keystore.ADAccountInput{Username: `CORP\svc`, Secret: secret}); err == nil {
			t.Errorf("accepted a password of %d characters", len(secret))
		}
	}

	card, err := r.svc.SetADAccount(actx, admin, "organization", r.acme, in)
	if err != nil || card.Own == nil || card.Own.Username != `CORP\svc-rmm` || card.Own.SetAt == nil || !card.CanManage || !card.CanTest {
		t.Fatalf("card = %+v %v", card, err)
	}
	site, err := r.svc.ADAccountCardOf(actx, admin, "site", r.hq)
	if err != nil || site.Own != nil || site.Inherited == nil || site.Inherited.ID != card.Own.ID {
		t.Fatalf("site card = %+v %v", site, err)
	}
	seen, err := r.svc.ADAccountCardOf(roctx, ro, "organization", r.acme)
	if err != nil || seen.Own == nil || seen.Own.Username != "" || seen.CanManage {
		t.Fatalf("read-only card = %+v %v", seen, err)
	}

	// Replacing keeps the record: one per level.
	again, err := r.svc.SetADAccount(actx, admin, "organization", r.acme, keystore.ADAccountInput{Username: "svc@corp.test", Secret: adOrgPassword})
	if err != nil || again.Own.ID != card.Own.ID || again.Own.Username != "svc@corp.test" {
		t.Fatalf("replaced = %+v %v", again, err)
	}
	if _, err := r.svc.SetADAccount(actx, admin, "site", r.hq, keystore.ADAccountInput{Username: `CORP\hq`, Secret: adSitePassword}); err != nil {
		t.Fatal(err)
	}
	if got := r.str(`SELECT count(*)::text FROM credentials WHERE kind = 'ad_account'`); got != "2" {
		t.Errorf("%s accounts, want 2", got)
	}
	open := func(org, s uuid.UUID) string {
		j, err := r.svc.OpenADAccount(r.ctx, org, &s, "test", nil)
		if err != nil {
			t.Fatal(err)
		}
		if j == nil {
			return ""
		}
		defer j.Wipe()
		return j.Username + " " + string(j.Secret)
	}
	branch := r.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, r.acme)
	if got := open(r.acme, r.hq); got != `CORP\hq `+adSitePassword {
		t.Errorf("HQ uses %q", got)
	}
	if got := open(r.acme, branch); got != "svc@corp.test "+adOrgPassword {
		t.Errorf("Branch uses %q", got)
	}
	// Another organization has none, even if the site named is this one's.
	if got := open(r.globex, r.gh) + open(r.globex, r.hq); got != "" {
		t.Errorf("Globex uses %q", got)
	}
	if _, err := r.svc.OpenADAccountByID(r.ctx, nil, r.globex, card.Own.ID, "test", nil); err == nil {
		t.Error("another organization opened the account by its ID")
	}

	// The generic routes leave it alone, and the list and the audit never hold the password.
	_, err = r.svc.CreateCredential(actx, admin, "organization", r.acme, keystore.CredentialInput{Name: "x", Kind: keystore.KindADAccount, Secret: "s"})
	wantErrKind(t, err, apperr.KindInvalid, "create")
	_, err = r.svc.UpdateCredential(actx, admin, card.Own.ID, keystore.CredentialPatch{Username: ptr(`CORP\second`)})
	wantErrKind(t, err, apperr.KindInvalid, "update")
	wantErrKind(t, r.svc.DeleteCredential(actx, admin, card.Own.ID), apperr.KindInvalid, "delete")
	list, err := r.svc.ListCredentials(actx, admin, "organization", r.acme)
	b, _ := json.Marshal(list)
	audited := r.str(`SELECT coalesce(string_agg(details::text, ' '), '') FROM audit_log`)
	if err != nil || len(list) != 1 || strings.Contains(string(b)+audited, "Marker") {
		t.Errorf("list %s / audit %s %v", b, audited, err)
	}

	// An export restored over a level that has an account leaves that one.
	file, err := r.svc.ExportCredentials(actx, admin, r.acme, "correct horse battery", uuid.Nil)
	if err != nil {
		t.Fatal(err)
	}
	r.step.set(uid, true)
	if err := r.svc.RemoveADAccount(actx, admin, "site", r.hq); err != nil {
		t.Fatal(err)
	}
	if _, err := r.svc.SetADAccount(actx, admin, "site", r.hq, keystore.ADAccountInput{Username: `CORP\new`, Secret: "n"}); err != nil {
		t.Fatal(err)
	}
	res, err := r.svc.ImportCredentials(actx, admin, r.acme, file, "correct horse battery", false)
	if err != nil || res.Created != 0 || res.Existing != 2 {
		t.Fatalf("import = %+v %v", res, err)
	}
	if err := r.svc.RemoveADAccount(actx, admin, "site", r.hq); err != nil {
		t.Fatal(err)
	}
	wantErrKind(t, r.svc.RemoveADAccount(actx, admin, "site", r.hq), apperr.KindNotFound, "removed twice")
	if got := open(r.acme, r.hq); got != "svc@corp.test "+adOrgPassword {
		t.Errorf("after removing the site's: %q", got)
	}
}

// The jobs: a change of the directory and a share backup are given the account
// by the server, sealed, and are refused while the keystore cannot open it.
func TestADAccountInJobs(t *testing.T) {
	r := readFx(t)
	r.svc.SetStepUp(stepAlways{})
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	// A technician of one site does not see the organization's rows; the account applies all the same.
	tech, _ := r.person("tech@example.com", rbac.RoleTechnician)

	source := &adaccount.Source{}
	source.Use(r.svc)
	cat, err := winmod.NewCatalog(source.Wrap(append(activedirectory.Actions(), backup.Actions()...))...)
	if err != nil {
		t.Fatal(err)
	}
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: make([]byte, 32)})
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	pub, priv := testKeys(t)
	js := jobs.New(r.db, audit.New(r.db, time.Now), jobkeys.Static(priv), time.Hour, time.Hour, log)
	js.SetWinmod(cat, modules.New(r.db, audit.New(r.db, time.Now), log), sealer)
	js.SetStepUp(stepAlways{})
	// The computer has an enrolled agent, so that jobs may be made for it.
	r.exec(`UPDATE devices SET agent_public_key = decode(repeat('ab', 32), 'hex'), enrolled_at = now(), agent_last_seen_at = now() WHERE id = $1`, r.dev.ID)
	caps := []string{agentproto.CapJobPwsh, agentproto.CapJobParams}
	poll := func() map[string]any {
		t.Helper()
		resp, err := js.Poll(r.ctx, r.dev.ID, caps)
		if err != nil || len(resp.Jobs) != 1 {
			t.Fatalf("poll %+v %v", resp, err)
		}
		p, err := agentproto.VerifyJob(pub, resp.Jobs[0], r.dev.ID.String(), time.Now())
		if err != nil {
			t.Fatal(err)
		}
		m := map[string]any{}
		if err := json.Unmarshal(p.Params, &m); err != nil {
			t.Fatal(err)
		}
		return m
	}
	if _, err := js.Poll(r.ctx, r.dev.ID, caps); err != nil {
		t.Fatal(err)
	}
	run := func(c access.Caller, action, params, confirm string) error {
		_, err := js.RunWinmod(actx, c, jobs.WinmodInput{DeviceID: r.dev.ID, Action: action, Params: json.RawMessage(params), Confirm: confirm})
		return err
	}
	unlock := `{"id":"` + adGroup + `"}`

	// No account: the controller acts as itself, and what is only about the account is refused.
	if err := run(admin, "active_directory.user_unlock", unlock, ""); err != nil {
		t.Fatal(err)
	}
	if got := poll(); got["credUser"] != nil || got["credPassword"] != nil {
		t.Errorf("a job with no account set: %v", got)
	}
	share := `{"device":"pc1","unc":"\\\\nas\\backups\\pc1"}`
	shareConfirm := "windows_backup.target_network_set_ad:pc1"
	wantErrKind(t, run(admin, "windows_backup.target_network_set_ad", share, shareConfirm), apperr.KindConflict, "share with no account")

	if _, err := r.svc.SetADAccount(actx, admin, "organization", r.acme, keystore.ADAccountInput{Username: `CORP\svc`, Secret: adOrgPassword}); err != nil {
		t.Fatal(err)
	}
	if err := run(tech, "active_directory.user_unlock", unlock, ""); err != nil {
		t.Fatal(err)
	}
	if got := poll(); got["credUser"] != `CORP\svc` || got["credPassword"] != adOrgPassword {
		t.Errorf("delivered %v", got)
	}
	// A read is the controller's own.
	if err := run(admin, "active_directory.status", `{}`, ""); err != nil {
		t.Fatal(err)
	}
	if got := poll(); got["credUser"] != nil {
		t.Errorf("a read was given the account: %v", got)
	}
	// A request that names its own user keeps it.
	if err := run(admin, "active_directory.user_unlock", `{"id":"`+adGroup+`","credUser":"CORP\\named","credPassword":"Typed-Now-1"}`, ""); err != nil {
		t.Fatal(err)
	}
	if got := poll(); got["credUser"] != `CORP\named` || got["credPassword"] != "Typed-Now-1" {
		t.Errorf("delivered %v", got)
	}
	if err := run(admin, "windows_backup.target_network_set_ad", share, shareConfirm); err != nil {
		t.Fatal(err)
	}
	if got := poll(); got["user"] != `CORP\svc` || got["password"] != adOrgPassword {
		t.Errorf("share backup delivered %v", got)
	}
	// Each use is a record that names the credential and the job; no job row holds the password.
	uses := r.str(`SELECT count(*)::text FROM audit_log a JOIN jobs j ON j.id::text = a.details->>'jobId'
		WHERE a.action = 'credential.reveal' AND a.actor_type = 'system' AND a.details->>'purpose' IN ('ad_change', 'backup_share')`)
	if uses != "2" {
		t.Errorf("%s uses on record, want 2", uses)
	}
	kept := r.str(`SELECT coalesce(string_agg(coalesce(params::text, '') || coalesce(winmod::text, ''), ' '), '') FROM jobs`) +
		r.str(`SELECT coalesce(string_agg(details::text, ' '), '') FROM audit_log`)
	if strings.Contains(kept, "Marker") {
		t.Error("the password is in a job or an audit record")
	}

	// The keystore cannot open it: refused, never run as SYSTEM.
	r.stopSocket()
	r.svc.SetClock(func() time.Time { return time.Now().Add(time.Hour) })
	before := r.str(`SELECT count(*)::text FROM jobs`)
	err = run(admin, "active_directory.user_unlock", unlock, "")
	if e, ok := apperr.As(err); !ok || e.Code != "keystore_sealed" || !strings.Contains(e.Message, "Settings, Keystore") {
		t.Fatalf("with no keystore: %v", err)
	}
	if after := r.str(`SELECT count(*)::text FROM jobs`); after != before {
		t.Error("a job was made")
	}
}

func testKeys(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return pub, priv
}
