package keystored

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// A credential's record is sealed to a key pair of its own: the keystore reads
// it with that key, counts the read apart from recovery-key reads, writes its
// log line first, and a record sealed for another credential does not open.
func TestCredentialReadsUseTheirOwnKeyCounterAndLog(t *testing.T) {
	k := readyKeystore(t, Options{Limits: Limits{OrgHour: 1, OrgDay: 1, TotalHour: 1}, CredentialLimits: Limits{OrgHour: 3, OrgDay: 10, TotalHour: 10}})
	pub, wrapped, _, err := k.CreateOrgKey("org1", "ckey1", "credential")
	if err != nil || len(pub) != escrowcrypto.EncSize {
		t.Fatalf("credential key: %d %v", len(pub), err)
	}
	c := escrowcrypto.Context{Org: "org1", Device: "credential", Volume: "cred1", Protector: "secret", OrgKey: "ckey1"}
	secret := "Fw!pass \"word\" <1> & tail\n\tz"
	enc, ct, err := escrowcrypto.SealRaw(pub, c.Info(), []byte(secret))
	if err != nil {
		t.Fatal(err)
	}
	req := CredentialRequest{RequestID: "rid-c1", Record: "cred1", Wrapped: wrapped, Context: c, Enc: enc, Ciphertext: ct}
	pt, err := k.ReadCredential(req)
	if err != nil || string(pt) != secret {
		t.Fatalf("read = %q %v", pt, err)
	}
	_, entries, _ := k.LogSince(0, 100)
	var logged bool
	for _, e := range entries {
		if e.Op == keystore.OpReadCredential && e.RequestID == "rid-c1" && e.Plaintext {
			logged = true
		}
		if strings.Contains(e.Record, secret) {
			t.Fatal("the log holds the secret")
		}
	}
	if !logged {
		t.Fatal("the read wrote no log line")
	}

	// The credential key is not the escrow key: it does not open as one, nor the other way round.
	if _, _, _, err := k.CreateOrgKey("org1", "ckey1", "escrow"); err != nil {
		t.Fatal(err)
	}
	other := req
	other.Context.OrgKey = "ckey2"
	if _, err := k.ReadCredential(other); err == nil {
		t.Fatal("a record opened under another key ID")
	}
	elsewhere := req
	elsewhere.Context.Volume = "cred2"
	if _, err := k.ReadCredential(elsewhere); err == nil {
		t.Fatal("a record sealed for one credential opened for another")
	}
	// A recovery-key read through the credential path is not possible: the escrow key's wrap does not open as a credential key.
	_, escrowWrapped, _, _ := k.CreateOrgKey("org1", "ekey", "escrow")
	asCred := req
	asCred.Wrapped, asCred.Context.OrgKey = escrowWrapped, "ekey"
	if _, err := k.ReadCredential(asCred); err == nil {
		t.Fatal("an escrow key opened a credential")
	}

	// The credential counter has its own room, and recovery-key reads their own.
	for i := range 2 {
		req.RequestID = "rid-c" + string(rune('2'+i))
		if pt, err := k.ReadCredential(req); err != nil {
			t.Fatalf("read %d: %v", i+2, err)
		} else {
			clear(pt)
		}
	}
	req.RequestID = "rid-c9"
	if _, err := k.ReadCredential(req); err == nil || !strings.Contains(err.Error(), "too often") {
		t.Fatalf("over the credential limit: %v", err)
	}
	er, _ := readReqFor(t, k, "org9", "rid-e1")
	if _, err := k.ReadEscrow(er); err != nil {
		t.Fatalf("a recovery-key read was blocked by credential reads: %v", err)
	}

	// A new KEK version re-wraps the credential key like any other.
	if _, _, err := k.RewrapOrgKey("org1", "ckey1", "credential", wrapped); err != nil {
		t.Fatalf("rewrap of a credential key: %v", err)
	}
}
