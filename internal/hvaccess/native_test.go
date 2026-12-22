package hvaccess

import (
	"bytes"
	"encoding/json"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"
)

// Tests of the Remote Desktop app front end's part of the contract (ADR-0107).

// The device RDP golden decodes strictly: it names no VM, address or port, and its token is a Secret.
func TestDeviceRDPGolden(t *testing.T) {
	b, err := os.ReadFile("testdata/relay_open_device_rdp.json")
	if err != nil {
		t.Fatal(err)
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	var p RDPRelayOpenParams
	if err := dec.Decode(&p); err != nil {
		t.Fatal(err)
	}
	if p.SessionID == "" || p.StreamURL == "" || string(p.Token.Reveal()) != "golden-test-token-not-secret" {
		t.Errorf("decoded %+v", p)
	}
	if ty := reflect.TypeOf(RDPRelayOpenParams{}); ty.NumField() != 3 {
		t.Errorf("the device relay takes sessionId, streamUrl and token only; it has %d fields", ty.NumField())
	}
	if ty := reflect.TypeOf(RDPRelayOpenParams{}); ty.Field(2).Type != reflect.TypeOf(Secret{}) {
		t.Error("the token is not a Secret")
	}
	if DeviceRDPActions[0] != "remote.rdp_relay_open" || DeviceRDPActions[1] != "remote.rdp_relay_close" || DeviceRDPModule != "remote" {
		t.Errorf("actions %v module %s", DeviceRDPActions, DeviceRDPModule)
	}
}

// Wire values are [MS-TSGU]'s, and the sizes the plan fixed hold together.
func TestNativeConstants(t *testing.T) {
	if PktTypeKeepalive != 0xD || PktTypeData != 0xA || PktTypeCloseChannelResponse != 0x11 || ExtAuthPaa != 2 || TunnelFieldPaaCookie != 1 {
		t.Error("a packet value changed")
	}
	if RedirDisableAll != 0x40000000 || RedirEnableAll != 0x80000000 {
		t.Error("a redirection value changed")
	}
	if TokenChars != 49 || TokenPrefix != "ergw1_" {
		t.Errorf("token form %q %d", TokenPrefix, TokenChars)
	}
	if NativeLimitDataChunkBytes > 65535 || NativeLimitReadLimitOpenBytes < 65536+8+2 || NativeLimitReadLimitBeforeAuthBytes != 4096 {
		t.Error("a size limit is out of its range")
	}
	if NativeLimitTokenSecondsMin > NativeLimitTokenSecondsDefault || NativeLimitTokenSecondsDefault > NativeLimitTokenSecondsMax {
		t.Error("the token lifetime default is outside its range")
	}
	// The spike's keepalive is 60 s; a lost client is three of them, and the agent's stream token outlives the 20 s wait.
	if NativeLimitClientLostSeconds < 3*NativeLimitKeepaliveSeconds || NativeLimitAgentStreamWaitSeconds >= NativeLimitAgentTokenSeconds {
		t.Error("keepalive, client_lost or the agent wait are out of step")
	}
	if FileAuthenticationLevel != 0 || FileAutoReconnect != 1 {
		t.Error("the file must say authentication level 0 (spike M-6) and allow a reconnect (ADR-0107)")
	}
	if !slices.Contains(FileSignScopeMustInclude, "PCB") || slices.Contains(FileSignScopeMayExclude, "PCB") {
		t.Error("PCB must be in the signed scope (spike M-5)")
	}
	for _, e := range []uint32{EProxyCookieBadPacket, EProxyCookieAuthenticationAccessDenied, EProxyInternalError} {
		if e&0x80000000 == 0 {
			t.Errorf("%#x is not a failure HRESULT", e)
		}
	}
}

// Every denial has a plain sentence, the new refusals and close reasons exist, and the audit names stay in their namespaces.
func TestNativeTexts(t *testing.T) {
	for _, d := range GatewayDenials {
		if d.Text == "" || !strings.HasSuffix(d.Text, ".") || !codeShape.MatchString(d.Code) {
			t.Errorf("denial %q: %q", d.Code, d.Text)
		}
	}
	for _, c := range []string{"rdp_off", "native_off", "gateway_off", "gateway_name_missing", "ip_only"} {
		if _, ok := Refusals[c]; !ok {
			t.Errorf("refusal %s is missing", c)
		}
	}
	for _, c := range []string{"client_closed", "client_lost", "not_connected", "rights_removed", "feature_off"} {
		if _, ok := CloseReasonFor(c); !ok {
			t.Errorf("close reason %s is missing", c)
		}
	}
	for _, a := range []string{AuditRemoteRDPNativeOpen, AuditRemoteRDPNativeClose, AuditRemoteRDPNativeDenied, AuditRdgwTunnelOpen, AuditRdgwTunnelReconnect, AuditRdgwTunnelDenied, AuditRdgwLockout, AuditRdgwUnknownToken} {
		if !strings.HasPrefix(a, "remote.") && !strings.HasPrefix(a, "rdgw.") {
			t.Errorf("native audit action %q", a)
		}
	}
	s := load(t)
	if !slices.Contains(s.Enums["relayKind"], KindDeviceRDP) || !slices.Contains(s.Enums["front"], "native") {
		t.Error("the session kind or front enum lacks the new value")
	}
}
