package firewall

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"regexp"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The three foreign actions are changes, kept by the server once the agent answers (a round trip), and the plain actions refuse a
// rule EasyRMM did not add.
func TestForeignActionsAreRoundTripChanges(t *testing.T) {
	for _, n := range []string{ActionForeignUpdate, ActionForeignDelete, ActionForeignEnable} {
		a := action(t, n)
		if a.Change == nil || !a.Change.RoundTrip || a.Change.Module != ChangeModule || a.Change.NeedPreview {
			t.Errorf("%s: change %+v", n, a.Change)
		}
		has := false
		for _, p := range a.Params {
			has = has || (p.Name == winmod.ParamOpID && p.Required && p.Type == winmod.GUID)
		}
		if !has {
			t.Errorf("%s has no required opId", n)
		}
		for _, want := range []string{"Install-ChangeRevert", "Assert-ForeignWritable", "Assert-NoOutboundAllowLoss", "Stop-ForeignFailed", "rule_not_restorable", "revert_pending"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s lacks %q", n, want)
			}
		}
		// The change is armed before the rule is touched.
		arm := strings.Index(a.Script, "$change = Open-ForeignChange")
		for _, mut := range []string{"Set-NetFirewallRule -InputObject", "Remove-NetFirewallRule -InputObject"} {
			if i := strings.LastIndex(a.Script, mut); i >= 0 && i < arm {
				t.Errorf("%s changes the rule (%s) before the change is armed", n, mut)
			}
		}
	}
}

func TestForeignUpdateNeedsASetting(t *testing.T) {
	if err := checkForeignUpdate(map[string]any{"displayName": "x", "opId": uuid.NewString()}); err == nil {
		t.Error("an update that changes nothing was accepted")
	}
	if err := checkForeignUpdate(map[string]any{"displayName": "x", "opId": uuid.NewString(), "description": "d"}); err != nil {
		t.Error(err)
	}
}

// The runner file is pinned by the SHA-256 each arming script carries, and its restore reads every rule back.
func TestRunnerConstantsMatchTheRunnerFile(t *testing.T) {
	b64 := regexp.MustCompile(`FromBase64String\('([A-Za-z0-9+/=]+)'\)`)
	sha := regexp.MustCompile(`\$ChangeRunSha = '([0-9a-f]{64})'`)
	for _, n := range []string{"foreign_update", "foreign_delete", "foreign_enable"} {
		s := script(n)
		m, h := b64.FindStringSubmatch(s), sha.FindStringSubmatch(s)
		if m == nil || h == nil {
			t.Fatalf("%s has no runner constants", n)
		}
		raw, err := base64.StdEncoding.DecodeString(m[1])
		if err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256(raw)
		if hex.EncodeToString(sum[:]) != h[1] {
			t.Errorf("%s: the runner's SHA-256 is not the one it carries", n)
		}
		for _, want := range []string{"function Restore-ChangeState", "function Test-ChangeProbe", "Invoke-ChangeRunner $ChangeOpId", "Compare-RuleSnapshot"} {
			if !strings.Contains(string(raw), want) {
				t.Errorf("%s: the runner lacks %q", n, want)
			}
		}
	}
}

func TestControlJobCarriesItsInput(t *testing.T) {
	id := uuid.New()
	for _, verb := range []string{"keep", "revert", "status"} {
		j := ControlJob(verb, changes.Change{ID: id, Module: ChangeModule}, rbac.PermDeviceConfigure)
		if j.Kind != KindChange || j.Platform != "windows" {
			t.Errorf("%s: %+v", verb, j)
		}
		if !strings.HasPrefix(j.Body, `[Console]::SetIn((New-Object System.IO.StringReader('{"opId":"`+id.String()+`","verb":"`+verb+`"}')))`) {
			t.Errorf("%s: the body does not start with its input: %.150s", verb, j.Body)
		}
		if !strings.HasSuffix(j.Body, ControlScript()) {
			t.Errorf("%s: the body is not the pinned script", verb)
		}
	}
	if sum := sha256.Sum256([]byte(ControlScript())); hex.EncodeToString(sum[:]) != pins["change_control"] {
		t.Error("change_control does not match its pin")
	}
}

func TestParseControlAndHostState(t *testing.T) {
	line := func(data string) string {
		return "noise\n" + winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`
	}
	for _, c := range []struct {
		data, want string
	}{
		{`{"verb":"keep","opId":"x","code":"kept","state":"kept"}`, changes.HostKept},
		{`{"verb":"keep","opId":"x","code":"already_reverted","state":"reverted"}`, changes.HostAlreadyReverted},
		{`{"verb":"keep","opId":"x","code":"revert_due","state":"armed"}`, changes.HostReverting},
		{`{"verb":"revert","opId":"x","code":"reverting","state":"reverting"}`, changes.HostReverting},
		{`{"verb":"status","opId":"x","code":"","state":"armed"}`, changes.HostArmed},
		{`{"verb":"status","opId":"x","code":"","state":"reverted"}`, changes.HostReverted},
		{`{"verb":"status","opId":"x","code":"","state":"revert_failed"}`, changes.HostRevertFailed},
		{`{"verb":"status","opId":"x","code":"","state":"unknown"}`, changes.HostUnknown},
	} {
		r, err := ParseControl(line(c.data))
		if err != nil || r.HostState() != c.want {
			t.Errorf("%s: %v %q, want %q", c.data, err, r.HostState(), c.want)
		}
	}
	if _, err := ParseControl("nothing here"); err == nil {
		t.Error("output without a result line was accepted")
	}
	if _, err := ParseControl(winmod.ResultPrefix + `{"ok":false,"version":1,"data":null,"error":{"code":"command_failed","message":"x"}}`); err == nil || err.Error() != "command_failed" {
		t.Errorf("a failed result: %v", err)
	}
}

// A description edit is read back on the computer: one the host did not keep fails the change (a foreign rule's is put back), so it
// can never be reported as kept while the host still has the old text. The rules list carries the description to show it.
func TestDescriptionEditIsReadBack(t *testing.T) {
	for _, n := range []string{"foreign_update", "rule_update"} {
		s := script(n)
		if !strings.Contains(s, "The computer did not keep the new description.") || !strings.Contains(s, "$splat.ContainsKey('Description')") {
			t.Errorf("%s does not read the description back", n)
		}
	}
	// A built-in rule's description is a resource string (@FirewallAPI.dll,-N): the edit is refused before anything changes
	// (the rc.27 proof: Windows did not keep a new text on "Remote Desktop - User Mode (TCP-In)").
	for _, n := range []string{"foreign_update", "rule_update"} {
		s := script(n)
		refuse := strings.Index(s, "'description_locked'")
		if refuse < 0 || !strings.Contains(s, ".Description).StartsWith('@')") ||
			!strings.Contains(s, "Windows supplies this rule's description; it can't be changed.") {
			t.Errorf("%s does not refuse a built-in rule's description", n)
		} else if set := strings.Index(s, "Set-NetFirewallRule -InputObject"); refuse > set {
			t.Errorf("%s refuses after it changed the rule", n)
		}
	}
	if !strings.Contains(script("rules"), "$fn_desc = [string]$fn_rule.Description") {
		t.Error("the rules list leaves out the description")
	}
}
