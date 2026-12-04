package keystored

import (
	"bytes"
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

const exportTestPass = "a long enough passphrase"

func sealed(t *testing.T, pub []byte, org, id, key, secret string) (enc, ct []byte) {
	t.Helper()
	enc, ct, err := escrowcrypto.SealRaw(pub, credCtx(org, id, key).Info(), []byte(secret))
	if err != nil {
		t.Fatal(err)
	}
	return enc, ct
}

func TestResealCredentialMovesARecordWithoutReturningIt(t *testing.T) {
	k := readyKeystore(t, Options{})
	pub1, w1, _, _ := k.CreateOrgKey("org1", "k1", "credential")
	_, w2, _, _ := k.CreateOrgKey("org1", "k2", "credential")
	secret := "s3cret \"value\""
	enc, ct := sealed(t, pub1, "org1", "c1", "k1", secret)
	r := ResealCredentialRequest{RequestID: "rid-1", Record: "c1", OldWrapped: w1, NewWrapped: w2,
		Old: credCtx("org1", "c1", "k1"), New: credCtx("org1", "c1", "k2"), Enc: enc, Ciphertext: ct}
	nenc, nct, err := k.ResealCredential(r)
	if err != nil {
		t.Fatal(err)
	}
	// It opens under the new key and no longer under the old.
	pt, err := k.ReadCredential(CredentialRequest{RequestID: "rid-2", Record: "c1", Wrapped: w2, Context: credCtx("org1", "c1", "k2"), Enc: nenc, Ciphertext: nct})
	if err != nil || string(pt) != secret {
		t.Fatalf("read after the move: %q %v", pt, err)
	}
	if _, err := k.ReadCredential(CredentialRequest{RequestID: "rid-3", Record: "c1", Wrapped: w1, Context: credCtx("org1", "c1", "k1"), Enc: nenc, Ciphertext: nct}); err == nil {
		t.Fatal("the moved record still opens under the old key")
	}
	_, entries, _ := k.LogSince(0, 100)
	var logged bool
	for _, e := range entries {
		if e.Op == keystore.OpResealCredential {
			logged = true
			if e.Plaintext || strings.Contains(e.Record, secret) {
				t.Fatalf("the re-seal's log line: %+v", e)
			}
		}
	}
	if !logged {
		t.Fatal("no log line for the re-seal")
	}

	bad := map[string]func(*ResealCredentialRequest){
		"same key":           func(r *ResealCredentialRequest) { r.New = r.Old },
		"another credential": func(r *ResealCredentialRequest) { r.New.Volume = "c2" },
		"another org":        func(r *ResealCredentialRequest) { r.New.Org = "org2" },
		"no new key":         func(r *ResealCredentialRequest) { r.NewWrapped = "" },
		"bad old wrap":       func(r *ResealCredentialRequest) { r.OldWrapped = "ks1.nonsense" },
		"bad new wrap":       func(r *ResealCredentialRequest) { r.NewWrapped = "ks1.nonsense" },
		"damaged record": func(r *ResealCredentialRequest) {
			r.Ciphertext = append([]byte{}, r.Ciphertext...)
			r.Ciphertext[0] ^= 1
		},
		"escrow key as new":   func(r *ResealCredentialRequest) { _, r.NewWrapped, _, _ = k.CreateOrgKey("org1", "k2", "escrow") },
		"wrong credential id": func(r *ResealCredentialRequest) { r.Old.Volume, r.New.Volume = "c9", "c9" },
	}
	for name, f := range bad {
		x := r
		f(&x)
		if _, _, err := k.ResealCredential(x); err == nil {
			t.Errorf("%s: the re-seal was accepted", name)
		}
	}
}

func TestExportAndImportCredentialsKeepSecretsInsideTheKeystore(t *testing.T) {
	k := readyKeystore(t, Options{})
	pub, wrapped, _, _ := k.CreateOrgKey("org1", "k1", "credential")
	secrets := map[string]string{"c1": "first-secret", "c2": "second \"secret\" \x01"}
	var recs []keystore.CredRecord
	for _, id := range []string{"c1", "c2"} {
		enc, ct := sealed(t, pub, "org1", id, "k1", secrets[id])
		recs = append(recs, keystore.CredRecord{ID: id, KeyID: "k1", Enc: enc, Ciphertext: ct, Meta: []byte(`{"name":"` + id + `"}`)})
	}
	salt := bytes.Repeat([]byte{7}, 16)
	req := ExportRequest{RequestID: "e1", Org: "org1", Keys: map[string]string{"k1": wrapped}, Passphrase: []byte(exportTestPass), Salt: salt, Batch: 1, Records: recs}
	out, err := k.ExportCredentials(req)
	if err != nil || len(out) != 2 {
		t.Fatalf("export: %v", err)
	}
	for _, o := range out {
		for _, s := range secrets {
			if bytes.Contains(o.Sealed, []byte(s)) {
				t.Fatal("the export holds a secret in the clear")
			}
		}
	}
	_, entries, _ := k.LogSince(0, 100)
	var logged bool
	for _, e := range entries {
		if e.Op == keystore.OpExportCredentials && e.Plaintext && e.Record == "n=2 batch=1" && e.RequestID == "e1" {
			logged = true
		}
	}
	if !logged {
		t.Fatal("no log line for the export")
	}

	// Import into another organization, with one record under a new ID.
	_, w2, _, _ := k.CreateOrgKey("org2", "k9", "credential")
	in := []keystore.CredRecord{{ID: "c1", Sealed: out[0].Sealed}, {ID: "c2", NewID: "c2b", Sealed: out[1].Sealed}}
	got, err := k.ImportCredentials(ImportRequest{RequestID: "i1", Org: "org2", SourceOrg: "org1", KeyID: "k9", Wrapped: w2, Passphrase: []byte(exportTestPass), Salt: salt, Records: in})
	if err != nil || len(got) != 2 || string(got[0].Meta) != `{"name":"c1"}` || got[1].NewID != "c2b" {
		t.Fatalf("import: %+v %v", got, err)
	}
	pt, err := k.ReadCredential(CredentialRequest{RequestID: "r1", Record: "c2b", Wrapped: w2, Context: credCtx("org2", "c2b", "k9"), Enc: got[1].Enc, Ciphertext: got[1].Ciphertext})
	if err != nil || string(pt) != secrets["c2"] {
		t.Fatalf("read of the imported record: %q %v", pt, err)
	}

	// Refusals.
	badOut := func(name string, r ExportRequest, wantCode string) {
		t.Helper()
		if _, err := k.ExportCredentials(r); err == nil {
			t.Errorf("%s: accepted", name)
		} else if e := (*Error)(nil); !errors.As(err, &e) || (wantCode != "" && e.Code != wantCode) {
			t.Errorf("%s: %v", name, err)
		}
	}
	x := req
	x.Passphrase = []byte("short")
	badOut("short passphrase", x, keystore.CodeBadRequest)
	x = req
	x.Salt = salt[:4]
	badOut("short salt", x, keystore.CodeBadRequest)
	x = req
	x.Records = nil
	badOut("no records", x, keystore.CodeBadRequest)
	x = req
	x.Keys = map[string]string{"other": wrapped}
	badOut("key not sent", x, keystore.CodeBadRequest)
	x = req
	x.Keys = map[string]string{"k1": "ks1.nonsense"}
	badOut("bad wrap", x, keystore.CodeBadRequest)
	x = req
	x.Org = "org2"
	badOut("another organization", x, keystore.CodeBadRequest)
	x = req
	x.Records = []keystore.CredRecord{{ID: "c1", KeyID: "k1", Enc: recs[1].Enc, Ciphertext: recs[1].Ciphertext}}
	badOut("another record's seal", x, keystore.CodeRefused)

	badIn := func(name string, mod func(*ImportRequest)) {
		t.Helper()
		r := ImportRequest{RequestID: "i2", Org: "org2", SourceOrg: "org1", KeyID: "k9", Wrapped: w2, Passphrase: []byte(exportTestPass), Salt: salt, Records: in}
		mod(&r)
		if _, err := k.ImportCredentials(r); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	badIn("wrong passphrase", func(r *ImportRequest) { r.Passphrase = []byte("another passphrase here") })
	badIn("wrong source organization", func(r *ImportRequest) { r.SourceOrg = "org3" })
	badIn("wrong salt", func(r *ImportRequest) { r.Salt = bytes.Repeat([]byte{8}, 16) })
	badIn("record under another ID", func(r *ImportRequest) {
		r.Records = []keystore.CredRecord{{ID: "c2", Sealed: out[0].Sealed}}
	})
	badIn("truncated", func(r *ImportRequest) { r.Records = []keystore.CredRecord{{ID: "c1", Sealed: out[0].Sealed[:20]}} })
	badIn("no records", func(r *ImportRequest) { r.Records = nil })
	badIn("bad key", func(r *ImportRequest) { r.Wrapped = "ks1.nonsense" })
	badIn("key of another org", func(r *ImportRequest) { r.Org = "org1" })
	badIn("long new id", func(r *ImportRequest) {
		r.Records = []keystore.CredRecord{{ID: "c1", NewID: strings.Repeat("x", 200), Sealed: out[0].Sealed}}
	})
	badIn("short passphrase", func(r *ImportRequest) { r.Passphrase = []byte("x") })
}

func TestExportCredentialsAreCountedPerRecordAndRebuiltFromTheLog(t *testing.T) {
	k := readyKeystore(t, Options{ExportLimits: Limits{OrgHour: 3, OrgDay: 10, TotalHour: 10}})
	pub, wrapped, _, _ := k.CreateOrgKey("org1", "k1", "credential")
	enc, ct := sealed(t, pub, "org1", "c1", "k1", "x-secret")
	rec := keystore.CredRecord{ID: "c1", KeyID: "k1", Enc: enc, Ciphertext: ct, Meta: []byte("{}")}
	req := ExportRequest{RequestID: "e1", Org: "org1", Keys: map[string]string{"k1": wrapped}, Passphrase: []byte(exportTestPass), Salt: bytes.Repeat([]byte{1}, 16), Batch: 1,
		Records: []keystore.CredRecord{rec, rec}}
	if _, err := k.ExportCredentials(req); err != nil {
		t.Fatal(err)
	}
	req.Records = []keystore.CredRecord{rec, rec}
	if _, err := k.ExportCredentials(req); err == nil {
		t.Fatal("four records went out under a limit of three an hour")
	}
	req.Records = []keystore.CredRecord{rec}
	if _, err := k.ExportCredentials(req); err != nil {
		t.Fatalf("the third record: %v", err)
	}
	_, entries, _ := k.LogSince(0, 100)
	c := newExportCounters(Limits{OrgHour: 3, OrgDay: 10, TotalHour: 10}, entries, k.opts.Now())
	if e := c.checkN("org1", k.opts.Now(), 1); e == nil || e.Code != keystore.CodeLimit {
		t.Fatalf("the counters rebuilt from the log: %v", e)
	}
	if e := c.checkN("org2", k.opts.Now(), 3); e != nil {
		t.Fatalf("another organization: %v", e)
	}
}
