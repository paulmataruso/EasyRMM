package agentproto

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestValidTamperKind(t *testing.T) {
	for _, k := range []string{TamperServiceStopped, TamperServiceDisabled, TamperServiceDeleted, TamperProtectionReverted, TamperUninstallBlocked} {
		if !ValidTamperKind(k) {
			t.Errorf("%q is refused", k)
		}
	}
	if ValidTamperKind("") || ValidTamperKind("uninstalled") {
		t.Error("an unknown kind is accepted")
	}
}

// The answer names the field tamperProtection, and omits it when protection is off.
func TestHeartbeatResponseTamperProtectionField(t *testing.T) {
	off, _ := json.Marshal(HeartbeatResponse{})
	if strings.Contains(string(off), "tamperProtection") {
		t.Errorf("an answer without protection names it: %s", off)
	}
	on, _ := json.Marshal(HeartbeatResponse{TamperProtection: &TamperProtection{Enabled: true, UninstallHash: "aA==", Salt: "bB==", Params: TamperParams}})
	for _, want := range []string{`"tamperProtection":{"enabled":true`, `"uninstallHash":"aA=="`, `"salt":"bB=="`, `"params":"argon2id$t=1,m=65536,p=4,k=32"`} {
		if !strings.Contains(string(on), want) {
			t.Errorf("answer %s lacks %s", on, want)
		}
	}
}
