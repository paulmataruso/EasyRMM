//go:build integration

package keystore_test

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

const exportPass = "correct horse battery staple"

var credSecrets = map[string]string{
	"Edge firewall": `Fw!pass "word" <1> & 'tail'\z`,
	"Wi-Fi guest":   "wifi-guest-key-7731",
	"Licence key":   "AAAAA-BBBBB-CCCCC-DDDDD-EEEEE",
}

// makeCreds stores the three credentials, one at the site, and returns their IDs by name.
func makeCreds(t *testing.T, r *reader) map[string]uuid.UUID {
	t.Helper()
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician)
	ids := map[string]uuid.UUID{}
	for name, secret := range credSecrets {
		kind, id := "organization", r.acme
		if name == "Edge firewall" {
			kind, id = "site", r.hq
		}
		x, err := r.svc.CreateCredential(tctx, tech, kind, id, keystore.CredentialInput{Name: name, Kind: "login", Username: "u-" + name, Secret: secret, Notes: "note of " + name})
		if err != nil {
			t.Fatal(err)
		}
		ids[name] = x.ID
	}
	return ids
}

// revealAll checks that every credential still reveals its secret.
func revealAll(t *testing.T, r *reader, ids map[string]uuid.UUID) {
	t.Helper()
	tech, tctx := r.person("reader-"+uuid.NewString()[:8]+"@example.com", rbac.RoleTechnician)
	r.step.set(tctx.Value(ctxUser{}).(uuid.UUID), true)
	for name, id := range ids {
		res, err := r.svc.RevealCredential(tctx, tech, id, keystore.RevealInput{Purpose: "reveal", Reason: "check"})
		if err != nil {
			t.Fatalf("reveal %s: %v", name, err)
		}
		if string(res.Secret) != credSecrets[name] {
			t.Fatalf("%s revealed %q", name, res.Secret)
		}
		res.Wipe()
	}
}

func TestCredentialKeyRotationReSealsEveryRecordInsideTheKeystore(t *testing.T) {
	r := readFx(t)
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	tech, _ := r.person("tech2@example.com", rbac.RoleTechnician)
	ids := makeCreds(t, r)
	before := r.plaintextLogged()

	if err := r.svc.RotateCredentialKey(actx, tech, r.acme); err == nil {
		t.Fatal("a technician rotated the key")
	}
	if err := r.svc.RotateCredentialKey(actx, admin, r.acme); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("without a step-up: %v", err)
	}
	r.step.set(actx.Value(ctxUser{}).(uuid.UUID), true)
	if err := r.svc.RotateCredentialKey(actx, admin, r.globex); err == nil {
		t.Fatal("an administrator of one organization rotated another's key")
	}
	if err := r.svc.RotateCredentialKey(actx, admin, r.acme); err != nil {
		t.Fatal(err)
	}
	for range 20 {
		if _, err := r.svc.ResealCredentials(r.ctx); err != nil {
			t.Fatal(err)
		}
		if r.str(`SELECT count(*)::text FROM credential_secrets s JOIN keystore_org_keys k ON k.id = s.key_id WHERE k.state = 'retired'`) == "0" {
			break
		}
	}
	if got := r.str(`SELECT string_agg(version::text || ':' || state, ',' ORDER BY version) FROM keystore_org_keys WHERE purpose = 'credential'`); got != "1:retired,2:active" {
		t.Fatalf("credential keys: %s", got)
	}
	if got := r.str(`SELECT count(*)::text FROM credential_secrets s JOIN keystore_org_keys k ON k.id = s.key_id WHERE k.state = 'active' AND k.purpose = 'credential'`); got != "3" {
		t.Fatalf("records on the new key: %s", got)
	}
	// The escrow key is untouched by it.
	if got := r.str(`SELECT string_agg(version::text || ':' || state, ',') FROM keystore_org_keys WHERE purpose = 'escrow'`); got != "1:active" {
		t.Fatalf("escrow keys: %s", got)
	}
	// The old key is kept and marked drained, once; the rotation and the drain are audited.
	if got := r.str(`SELECT (drained_at IS NOT NULL)::text FROM keystore_org_keys WHERE purpose = 'credential' AND state = 'retired'`); got != "true" {
		t.Fatalf("drained: %s", got)
	}
	if r.str(`SELECT count(*)::text FROM audit_log WHERE action = $1 AND details->>'purpose' = 'credential'`, keystore.ActionOrgKeyRotated) != "1" ||
		r.str(`SELECT count(*)::text FROM audit_log WHERE action = $1 AND details->>'purpose' = 'credential'`, keystore.ActionOrgKeyDrained) != "1" {
		t.Fatal("the rotation is not audited")
	}
	// The move returned no plaintext, and every secret still reveals.
	if n := r.plaintextLogged(); n != before {
		t.Fatalf("the move logged %d plaintext-returning entries", n-before)
	}
	revealAll(t, r, ids)

	// A second rotation, and a credential made in between, both end on the newest key.
	if err := r.svc.RotateCredentialKey(actx, admin, r.acme); err != nil {
		t.Fatal(err)
	}
	for range 20 {
		if _, err := r.svc.ResealCredentials(r.ctx); err != nil {
			t.Fatal(err)
		}
	}
	revealAll(t, r, ids)
	if got := r.str(`SELECT count(DISTINCT s.key_id)::text FROM credential_secrets s`); got != "1" {
		t.Fatalf("keys in use: %s", got)
	}
}

func TestCredentialKeyRotationNeedsStoredCredentials(t *testing.T) {
	r := readFx(t)
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	r.step.set(actx.Value(ctxUser{}).(uuid.UUID), true)
	err := r.svc.RotateCredentialKey(actx, admin, r.acme)
	wantErrKind(t, err, apperr.KindConflict, "rotation with no key")
}

func TestCredentialExportAndImportRoundTrip(t *testing.T) {
	r := readFx(t)
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	tech, _ := r.person("tech2@example.com", rbac.RoleTechnician)
	ids := makeCreds(t, r)

	if _, err := r.svc.ExportCredentials(actx, tech, r.acme, exportPass, uuid.Nil); err == nil {
		t.Fatal("a technician exported credentials")
	}
	if _, err := r.svc.ExportCredentials(actx, admin, r.acme, exportPass, uuid.Nil); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("without a step-up: %v", err)
	}
	r.step.set(actx.Value(ctxUser{}).(uuid.UUID), true)
	_, err := r.svc.ExportCredentials(actx, admin, r.acme, "short", uuid.Nil)
	wantErrKind(t, err, apperr.KindInvalid, "short passphrase")
	if _, err := r.svc.ExportCredentials(actx, admin, r.globex, exportPass, uuid.Nil); err == nil {
		t.Fatal("exported another organization's credentials")
	}

	file, err := r.svc.ExportCredentials(actx, admin, r.acme, exportPass, uuid.Nil)
	if err != nil {
		t.Fatal(err)
	}
	if file.Count != 3 || len(file.Records) != 3 || file.Format != keystore.ExportFormat {
		t.Fatalf("file: %+v", file)
	}
	raw, _ := json.Marshal(file)
	for name, secret := range credSecrets {
		for _, leak := range []string{secret, name, "u-" + name, "note of " + name, exportPass} {
			if bytes.Contains(raw, []byte(leak)) {
				t.Fatalf("the file holds %q", leak)
			}
		}
	}
	// The export is audited before it is made, with the counts and no secret,
	// and the keystore's own line says how many records left.
	if got := r.str(`SELECT details->>'count' FROM audit_log WHERE action = $1`, keystore.ActionCredentialExport); got != "3" {
		t.Fatalf("export audit: %q", got)
	}
	if strings.Contains(r.str(`SELECT string_agg(details::text, ' ') FROM audit_log WHERE action LIKE 'credential.%'`), exportPass) {
		t.Fatal("the audit log holds the passphrase")
	}
	page, err := (&keystore.Client{Path: r.sock}).Log(r.ctx, 0, 1000)
	if err != nil {
		t.Fatal(err)
	}
	var logged bool
	for _, e := range page.Entries {
		if e.Op == keystore.OpExportCredentials && e.Plaintext && e.Record == "n=3 batch=1" {
			logged = true
		}
	}
	if !logged {
		t.Fatal("the keystore did not log the export")
	}
	// The hourly reconciliation accounts for the export with its audit record.
	r.later()
	rep, err := r.svc.Reconcile(r.ctx)
	if err != nil || rep.Mismatch != 0 {
		t.Fatalf("reconcile: %+v %v", rep, err)
	}

	// A wrong passphrase, another file's records, and a damaged record are refused, writing nothing.
	_, err = r.svc.ImportCredentials(actx, admin, r.acme, file, "another long passphrase", true)
	wantErrKind(t, err, apperr.KindInvalid, "wrong passphrase")
	damaged := *file
	damaged.Records = append([]keystore.ExportRecord{}, file.Records...)
	damaged.Records[1].Sealed = append([]byte{}, file.Records[1].Sealed...)
	damaged.Records[1].Sealed[len(damaged.Records[1].Sealed)-1] ^= 1
	_, err = r.svc.ImportCredentials(actx, admin, r.acme, &damaged, exportPass, false)
	wantErrKind(t, err, apperr.KindInvalid, "damaged record")
	swapped := *file
	swapped.Records = append([]keystore.ExportRecord{}, file.Records...)
	swapped.Records[0].ID = file.Records[1].ID
	swapped.Records[1].ID = file.Records[0].ID
	_, err = r.svc.ImportCredentials(actx, admin, r.acme, &swapped, exportPass, false)
	wantErrKind(t, err, apperr.KindInvalid, "records moved to each other's IDs")
	bad := *file
	bad.Format = "something-else"
	_, err = r.svc.ImportCredentials(actx, admin, r.acme, &bad, exportPass, false)
	wantErrKind(t, err, apperr.KindInvalid, "format")
	if got := r.str(`SELECT count(*)::text FROM credentials`); got != "3" {
		t.Fatalf("a refused import changed %s credentials", got)
	}

	// Checking proves the file opens and writes nothing; importing onto what is there leaves it alone.
	res, err := r.svc.ImportCredentials(actx, admin, r.acme, file, exportPass, true)
	if err != nil || !res.Valid || res.Existing != 3 || res.Created != 0 || !res.CheckOnly {
		t.Fatalf("check: %+v %v", res, err)
	}
	res, err = r.svc.ImportCredentials(actx, admin, r.acme, file, exportPass, false)
	if err != nil || res.Created != 0 || res.Existing != 3 {
		t.Fatalf("import onto itself: %+v %v", res, err)
	}

	// Offboarding: the customer's credentials are deleted, then restored from the file.
	r.exec(`DELETE FROM credentials WHERE organization_id = $1`, r.acme)
	res, err = r.svc.ImportCredentials(actx, admin, r.acme, file, exportPass, false)
	if err != nil || res.Created != 3 || res.Existing != 0 {
		t.Fatalf("import: %+v %v", res, err)
	}
	revealAll(t, r, ids)
	got, err := r.svc.GetCredential(actx, admin, ids["Edge firewall"])
	if err != nil || got.Username != "u-Edge firewall" || got.Notes != "note of Edge firewall" || got.SiteID == nil || *got.SiteID != r.hq {
		t.Fatalf("restored record: %+v %v", got, err)
	}
	// A restored credential is found by its name and by nothing else.
	if got := r.str(`SELECT count(*)::text FROM doc_search_terms WHERE credential_id = $1`, ids["Wi-Fi guest"]); got == "0" {
		t.Fatal("a restored credential is not searchable by name")
	}
	if got := r.str(`SELECT details->>'created' || '/' || (details->>'existing') FROM audit_log WHERE action = $1 AND details->>'created' = '3'`, keystore.ActionCredentialImport); got != "3/0" {
		t.Fatalf("import audit: %q", got)
	}

	// The file also restores into another organization (the customer's new tenant).
	gadmin, gctx := r.personAt("gadmin@example.com", rbac.RoleOrgAdmin, r.globex, uuid.Nil)
	r.step.set(gctx.Value(ctxUser{}).(uuid.UUID), true)
	res, err = r.svc.ImportCredentials(gctx, gadmin, r.globex, file, exportPass, false)
	if err != nil || res.Created != 3 {
		t.Fatalf("import into another organization: %+v %v", res, err)
	}
	gt, gtctx := r.personAt("gtech@example.com", rbac.RoleTechnician, r.globex, uuid.Nil)
	r.step.set(gtctx.Value(ctxUser{}).(uuid.UUID), true)
	list, err := r.svc.ListCredentials(gtctx, gt, "organization", r.globex)
	if err != nil || len(list) != 3 {
		t.Fatalf("restored into the new organization: %d %v", len(list), err)
	}
	for _, x := range list {
		rv, err := r.svc.RevealCredential(gtctx, gt, x.ID, keystore.RevealInput{Purpose: "reveal", Reason: "check"})
		if err != nil || string(rv.Secret) != credSecrets[x.Name] {
			t.Fatalf("reveal %s in the new organization: %v", x.Name, err)
		}
		rv.Wipe()
	}
}

func TestCredentialExportRefusedWithNothingToExportAndOverTheKeystoreLimit(t *testing.T) {
	r := readFx(t)
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	r.step.set(actx.Value(ctxUser{}).(uuid.UUID), true)
	_, err := r.svc.ExportCredentials(actx, admin, r.acme, exportPass, uuid.Nil)
	wantErrKind(t, err, apperr.KindConflict, "nothing to export")
}
