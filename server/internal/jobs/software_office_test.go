package jobs

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/office"
)

// decodeOfficeArg reads the script argument: base64 of the request's JSON.
func decodeOfficeArg(arg string) (office.ScriptInput, error) {
	var in office.ScriptInput
	raw, err := base64.StdEncoding.DecodeString(arg)
	if err != nil {
		return in, err
	}
	return in, json.Unmarshal(raw, &in)
}

func officeSW(action string, r *office.Request) Software {
	return Software{Action: action, Manager: ManagerOffice, Office: r}
}

func TestOfficeSoftwareShape(t *testing.T) {
	req := &office.Request{Products: []string{"O365ProPlusRetail"}, Channel: "Current", Languages: []string{"en-us"},
		Activation: office.Activation{Mode: office.ModeSignin}, AcceptEULA: true, Edition: "32"}
	sw := officeSW("install", req)
	if l := sw.label(); !strings.HasPrefix(l, "Install ") || !strings.HasSuffix(l, "(32-bit)") {
		t.Errorf("label %q", l)
	}
	args := sw.args()
	var in office.ScriptInput
	var derr error
	if len(args) == 1 {
		in, derr = decodeOfficeArg(args[0])
	}
	if len(args) != 1 || derr != nil || in.Edition != "32" || in.Products[0] != "O365ProPlusRetail" {
		t.Errorf("args %q", args)
	}
	if sw.Platform() != "windows" || managers[ManagerOffice].shell != agentproto.ShellPowerShell || !strings.HasPrefix(managers[ManagerOffice].script, adminOnlyScript) {
		t.Error("manager")
	}
	// A request that does not validate still has a label and no argument that could mislead.
	bad := officeSW("install", &office.Request{Products: []string{"nope"}})
	if bad.label() != "Office install" || len(bad.args()) != 2 {
		t.Errorf("bad: %q %q", bad.label(), bad.args())
	}
	if (Software{Action: "repair", Manager: ManagerOffice}).label() != "Office repair" {
		t.Error("no request")
	}
	// Software stays comparable (policies group by it).
	m := map[Software]int{sw: 1}
	if m[sw] != 1 {
		t.Error("map")
	}
}

func TestOfficeSoftwareChecks(t *testing.T) {
	good := &office.Request{Products: []string{"ProPlus2024Volume"}, Channel: "PerpetualVL2024", Languages: []string{"en-us"},
		Activation: office.Activation{Mode: office.ModeKMS}, AcceptEULA: true}
	f := apperr.Fields{}
	officeSW("install", good).Check(f)
	if err := f.Err(); err != nil {
		t.Errorf("good request: %v", err)
	}
	for name, c := range map[string]struct {
		sw    Software
		field string
	}{
		"no request": {officeSW("install", nil), "office"},
		"action":     {officeSW("upgrade", good), "action"},
		"channel":    {officeSW("install", &office.Request{Products: []string{"ProPlus2024Volume"}, Channel: "Current", Languages: []string{"en-us"}, AcceptEULA: true, Activation: office.Activation{Mode: office.ModeKMS}}), "office.channel"},
		"version":    {Software{Action: "install", Manager: ManagerOffice, Version: "1", Office: good}, "version"},
		"package":    {Software{Action: "install", Manager: ManagerOffice, Package: "x", Office: good}, "package"},
	} {
		f := apperr.Fields{}
		c.sw.Check(f)
		if f[c.field] == "" {
			t.Errorf("%s: fields %v", name, f)
		}
	}
	if windowsBuild("22631.4460") != 22631 || windowsBuild("x") != 0 || windowsBuild("") != 0 || windowsBuild("-5.1") != 0 || windowsBuild("20348") != 20348 {
		t.Error("windowsBuild")
	}
	if goArchToOS("arm64") != "arm64" || goArchToOS("386") != "x86" || goArchToOS("amd64") != "x64" || goArchToOS("") != "x64" {
		t.Error("goArchToOS")
	}
	s := &Service{}
	if s.officeKnown("Current", "16.0.1.1") {
		t.Error("known without a feed")
	}
	s.SetOfficeFeed(fakeFeedUnit{})
	if !s.officeKnown("Current", "16.0.1.1") {
		t.Error("feed not used")
	}
	d := officeDetails(officeSW("install", good), mustResolve(t, good))
	if d["kmsHost"] != "" || d["activation"] != "kms" || d["acceptEula"] != true {
		t.Errorf("details %v", d)
	}
	saved := *good
	saved.Activation.SavedFrom = "abc"
	if officeDetails(officeSW("install", &saved), mustResolve(t, &saved))["savedFrom"] != "abc" {
		t.Error("savedFrom not in the audit details")
	}
}

type fakeFeedUnit struct{}

func (fakeFeedUnit) Known(string, string) bool { return true }

func mustResolve(t *testing.T, r *office.Request) *office.Resolved {
	t.Helper()
	res, err := office.Validate(office.ActionInstall, *r, office.Env{})
	if err != nil {
		t.Fatal(err)
	}
	return res
}
