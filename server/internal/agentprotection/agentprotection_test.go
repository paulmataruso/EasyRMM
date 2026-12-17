package agentprotection

import (
	"bytes"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestDeriveIsSaltedAndDeterministic(t *testing.T) {
	salt := bytes.Repeat([]byte{1}, saltLen)
	a := Derive("correct horse", salt)
	if len(a) != argonKeyLen {
		t.Fatalf("key length %d", len(a))
	}
	if !bytes.Equal(a, Derive("correct horse", salt)) {
		t.Error("not deterministic")
	}
	if bytes.Equal(a, Derive("correct horsf", salt)) || bytes.Equal(a, Derive("correct horse", bytes.Repeat([]byte{2}, saltLen))) {
		t.Error("another password or salt gave the same verifier")
	}
}

// The parameters the agent is told are the ones the server derives with.
func TestParamsNameTheCost(t *testing.T) {
	if agentproto.TamperParams != "argon2id$t=1,m=65536,p=4,k=32" || argonTime != 1 || argonMemory != 65536 || argonThreads != 4 || argonKeyLen != 32 {
		t.Errorf("params %q do not match the constants", agentproto.TamperParams)
	}
}
