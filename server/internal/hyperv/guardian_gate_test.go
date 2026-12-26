package hyperv

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
)

// keyOutputs is a receive's journal outputs with a one-time key of that modulus, in that state, named by that key ID.
func keyOutputs(mod []byte, state, keyID string) json.RawMessage {
	return json.RawMessage(fmt.Sprintf(`[{"index":0,"kind":"key","value":"EasyRMM-guardian-receive-x","state":%q,"publicKey":{"modulus":%q,"exponent":"AQAB","keyId":%q}}]`,
		state, base64.StdEncoding.EncodeToString(mod), keyID))
}

// The send is given only a key the receive makes: RSA 3072 (a 384-byte modulus with its top bit set), named by the SHA-256 of its
// modulus, and still there.
func TestReceiveKeyOf(t *testing.T) {
	mod := make([]byte, 384)
	for i := range mod {
		mod[i] = byte(i)
	}
	mod[0] = 0xc1
	sum := sha256.Sum256(mod)
	id := hex.EncodeToString(sum[:])
	if k := receiveKeyOf(keyOutputs(mod, "exists", id)); k == nil || k.KeyID != id || k.Exponent != "AQAB" {
		t.Fatalf("a good key reads as %+v", k)
	}
	short := mod[:256]
	ss := sha256.Sum256(short)
	low := append([]byte{0x01}, mod[1:]...)
	ls := sha256.Sum256(low)
	for name, out := range map[string]json.RawMessage{
		"gone":            keyOutputs(mod, "gone", id),
		"another key ID":  keyOutputs(mod, "exists", hex.EncodeToString(ss[:])),
		"RSA 2048":        keyOutputs(short, "exists", hex.EncodeToString(ss[:])),
		"not 3072 bits":   keyOutputs(low, "exists", hex.EncodeToString(ls[:])),
		"no key output":   json.RawMessage(`[{"kind":"guardian","state":"exists"}]`),
		"not the outputs": json.RawMessage(`{}`),
	} {
		if k := receiveKeyOf(out); k != nil {
			t.Errorf("%s: read as %+v", name, k)
		}
	}
}

// A guardian is copied from a host only when that host's read shows it local, with both keys, and exportable.
func TestRequireExportable(t *testing.T) {
	yes, no := true, false
	hg := func(local, here bool, exp *bool) *guardian.HostGuardians {
		return &guardian.HostGuardians{Available: true, Guardians: []guardian.HostGuardian{{
			Guardian: guardian.Guardian{SigningThumbprint: hv1Sign, EncryptionThumbprint: hv1Enc, SigningKeyHere: here, EncryptionKeyHere: here},
			Local:    local, Exportable: exp}}}
	}
	if err := requireExportable(hg(true, true, &yes), hv1Sign, hv1Enc); err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]struct {
		hg   *guardian.HostGuardians
		sign string
		code string
	}{
		"not listed":     {hg(true, true, &yes), hv2Sign, CodeGuardianMismatch},
		"not exportable": {hg(true, true, &no), hv1Sign, CodeGuardianNotExportable},
		"unknown policy": {hg(true, true, nil), hv1Sign, CodeGuardianNotExportable},
		"keys elsewhere": {hg(false, false, &yes), hv1Sign, CodeGuardianNotExportable},
	} {
		err := requireExportable(c.hg, c.sign, hv1Enc)
		if e, ok := apperr.As(err); !ok || e.Code != c.code {
			t.Errorf("%s: %v", name, err)
		}
	}
}
