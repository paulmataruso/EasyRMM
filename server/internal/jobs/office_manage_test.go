package jobs

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The lifecycle half of the Office script (office-manage.ps1: update, repair,
// change channel, uninstall) is tested the same way as the install half: pure
// functions on recorded facts, plus Invoke-OfficeManage with Get-OfficeFacts
// replaced, for every outcome that is decided before anything is run.

func TestOfficeScriptJoined(t *testing.T) {
	script := strings.ReplaceAll(officeScript, "\r\n", "\n")
	if !strings.HasSuffix(script, officeMainTail) {
		t.Fatal("the joined Office script must still end with the call to Invoke-OfficeMain")
	}
	for _, fn := range []string{"function Invoke-OfficeManage", "function Test-OfficeManageRequest", "function Invoke-OfficeClientUpdate"} {
		if strings.Count(script, fn) != 1 {
			t.Errorf("the joined script must hold %q once", fn)
		}
	}
	if strings.Index(script, "function Invoke-OfficeManage") > strings.Index(script, officeMainCall) {
		t.Error("the lifecycle functions must come before the call that runs the script")
	}
}

// TestOfficeUpdateMatchesLibrary keeps the update request of the script in
// step with the library script win.software.office-update, which it reuses
// (a library script has a param block, so it cannot be dot-sourced into a job).
func TestOfficeUpdateMatchesLibrary(t *testing.T) {
	b, err := os.ReadFile(filepath.Join("..", "scriptlib", "library", "windows", "software", "office-update.ps1"))
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{
		"'/update', 'user', 'updatepromptuser=false', ('forceappshutdown=' + $close), 'displaylevel=false'",
		"OfficeC2RClient.exe",
		"enableautomaticupdates",
		"SOFTWARE\\Policies\\Microsoft\\office\\16.0\\common\\officeupdate",
	} {
		if !strings.Contains(string(b), s) {
			t.Errorf("office-update.ps1 lost %q", s)
		}
		if !strings.Contains(officeManage, s) {
			t.Errorf("office-manage.ps1 lost %q", s)
		}
	}
}

func officeManageCases(t *testing.T) []officeCase {
	var cs []officeCase
	add := func(name, expr, want string, contains bool) { cs = append(cs, officeCase{name, expr, want, contains}) }

	req := func(mod func(m map[string]any)) string {
		return "Test-OfficeManageRequest (ConvertFrom-OfficeArgument " + psq(officeReq(mod)) + ")"
	}
	action := func(a string, mod func(m map[string]any)) func(m map[string]any) {
		return func(m map[string]any) {
			m["action"] = a
			m["products"] = []string{}
			m["channel"] = ""
			m["languages"] = []string{}
			if mod != nil {
				mod(m)
			}
		}
	}
	// Valid requests as the server sends them.
	add("manage update", req(action("update", nil)), "", false)
	add("manage update pinned", req(action("update", func(m map[string]any) { m["version"] = "16.0.17932.20500" })), "", false)
	add("manage repair", req(action("repair", func(m map[string]any) { m["closeApps"] = true })), "", false)
	add("manage uninstall all", req(action("uninstall", func(m map[string]any) { m["acceptEula"] = false })), "", false)
	add("manage uninstall one", req(action("uninstall", func(m map[string]any) { m["products"] = []string{"VisioPro2024Volume"}; m["acceptEula"] = false })), "", false)
	add("manage change channel", req(action("change_channel", func(m map[string]any) {
		m["products"] = []string{"O365ProPlusRetail"}
		m["channel"] = "MonthlyEnterprise"
	})), "", false)
	// Refusals, including hostile values.
	for _, b := range []struct {
		name, want string
		mod        func(m map[string]any)
	}{
		{"update without licence", "licence terms", action("update", func(m map[string]any) { m["acceptEula"] = false })},
		{"change channel without licence", "licence terms", action("change_channel", func(m map[string]any) {
			m["products"] = []string{"O365ProPlusRetail"}
			m["channel"] = "Current"
			m["acceptEula"] = false
		})},
		{"change channel without products", "Choose the Office products", action("change_channel", func(m map[string]any) { m["channel"] = "Current" })},
		{"change channel without channel", "Choose the channel", action("change_channel", func(m map[string]any) { m["products"] = []string{"O365ProPlusRetail"} })},
		{"change channel wrong family", "does not belong", action("change_channel", func(m map[string]any) {
			m["products"] = []string{"O365ProPlusRetail"}
			m["channel"] = "PerpetualVL2024"
		})},
		{"unknown channel", "channel is not one", action("update", func(m map[string]any) { m["channel"] = "BetaChannel" })},
		{"hostile product", "not one EasyRMM knows", action("uninstall", func(m map[string]any) { m["products"] = []string{`x"><Remove All="TRUE`} })},
		{"version on repair", "only used when", action("repair", func(m map[string]any) { m["version"] = "16.0.17932.20500" })},
		{"version words", "version is not valid", action("update", func(m map[string]any) { m["version"] = "latest" })},
		{"language injection", "language code", action("change_channel", func(m map[string]any) {
			m["products"] = []string{"O365ProPlusRetail"}
			m["channel"] = "Current"
			m["languages"] = []string{`en-us"><Property`}
		})},
		{"exclude app", "leave out", action("change_channel", func(m map[string]any) {
			m["products"] = []string{"O365ProPlusRetail"}
			m["channel"] = "Current"
			m["excludeApps"] = []string{"Excel; calc"}
		})},
		{"unknown action", "not one this script runs", func(m map[string]any) { m["action"] = "reinstall" }},
	} {
		add("manage refuse "+b.name, req(b.mod), b.want, true)
	}

	// The XML of each action, written with System.Xml.
	xml := func(mod func(m map[string]any), c, ids string) string {
		return "New-OfficeManageXml (ConvertFrom-OfficeArgument " + psq(officeReq(mod)) + ") (" + psq(officeFixture(t, c)) + " | ConvertFrom-Json) " + ids
	}
	tail := `<Property Name="FORCEAPPSHUTDOWN" Value="FALSE" /><Display Level="None" AcceptEULA="TRUE" /></Configuration>`
	add("manage xml uninstall all", xml(action("uninstall", nil), "c2r-ltsc2024.json", "@()"),
		`<Configuration><Remove All="TRUE" />`+tail, false)
	add("manage xml uninstall one", xml(action("uninstall", nil), "c2r-ltsc2024.json", "@('VisioPro2024Volume')"),
		`<Configuration><Remove><Product ID="VisioPro2024Volume" /></Remove>`+tail, false)
	add("manage xml pinned update keeps excluded apps", xml(action("update", func(m map[string]any) { m["version"] = "16.0.17932.20500" }), "c2r-ltsc2024.json", "@('ProPlus2024Volume')"),
		`<Configuration><Add OfficeClientEdition="64" Channel="PerpetualVL2024" Version="16.0.17932.20500"><Product ID="ProPlus2024Volume"><Language ID="MatchInstalled" /><ExcludeApp ID="Groove" /><ExcludeApp ID="Lync" /></Product></Add>`+tail, false)
	add("manage xml change channel", xml(action("change_channel", func(m map[string]any) {
		m["products"] = []string{"O365ProPlusRetail"}
		m["channel"] = "MonthlyEnterprise"
	}), "c2r-m365.json", "@('O365ProPlusRetail')"),
		`<Configuration><Add OfficeClientEdition="64" Channel="MonthlyEnterprise"><Product ID="O365ProPlusRetail"><Language ID="MatchInstalled" /></Product></Add>`+tail, false)
	add("manage xml hostile language stays a value", "$x = [xml](New-OfficeManageXml @{ Action = 'change_channel'; Channel = 'Current'; Version = ''; Languages = @('a\"><Property Name=\"x'); ExcludeApps = @(); CloseApps = $false } @{ Platform = 'x64'; CDNBaseUrl = ''; ExcludedApps = @() } @('O365ProPlusRetail')); "+
		"'{0}|{1}' -f @($x.Configuration.Property).Count, $x.Configuration.Add.Product.Language.ID", "1|a\"><Property Name=\"x", false)

	// What is decided before anything runs: the computer's state.
	mgr := func(rm func(m map[string]any), fm func(m map[string]any)) string {
		return "& { function Get-OfficeFacts { " + psq(officeFacts(fm)) + " | ConvertFrom-Json }; @(Invoke-OfficeManage (ConvertFrom-OfficeArgument " + psq(officeReq(rm)) + "))[-1] }"
	}
	have := withC2R(t, "c2r-ltsc2024.json", nil)
	for _, a := range []string{"update", "repair"} {
		add("manage "+a+" with no Office is exit 3", mgr(action(a, nil), nil), "3", false)
	}
	add("manage change channel with no Office is exit 3", mgr(action("change_channel", func(m map[string]any) {
		m["products"] = []string{"O365ProPlusRetail"}
		m["channel"] = "Current"
	}), nil), "3", false)
	add("manage uninstall with no Office is done", mgr(action("uninstall", nil), nil), "0", false)
	add("manage uninstall with MSI Office only is done", mgr(action("uninstall", nil), func(m map[string]any) { m["MsiOffice"] = []string{"Office 2016"} }), "0", false)
	add("manage partly installed update", mgr(action("update", nil), withC2R(t, "c2r-partial.json", nil)), "1", false)
	add("manage partly installed uninstall without a product", mgr(action("uninstall", func(m map[string]any) { m["products"] = []string{} }), withC2R(t, "c2r-partial.json", nil)), "1", false)
	add("finish xml of an interrupted install", "New-OfficeFinishXml (ConvertFrom-OfficeArgument "+psq(officeReq(action("uninstall", func(m map[string]any) { m["products"] = []string{"ProPlus2024Volume"} })))+") ("+psq(officeFixture(t, "c2r-partial.json"))+" | ConvertFrom-Json)",
		`<Configuration><Add OfficeClientEdition="64" Channel="PerpetualVL2024"><Product ID="ProPlus2024Volume"><Language ID="en-us" /></Product></Add><Display Level="None" AcceptEULA="TRUE" /></Configuration>`, false)
	add("manage partly installed repair", mgr(action("repair", nil), withC2R(t, "c2r-partial.json", nil)), "1", false)
	add("manage repair with apps open", mgr(action("repair", nil), withC2R(t, "c2r-ltsc2024.json", func(m map[string]any) { m["Running"] = []string{"EXCEL"} })), "2", false)
	add("manage uninstall with apps open", mgr(action("uninstall", nil), withC2R(t, "c2r-ltsc2024.json", func(m map[string]any) { m["Running"] = []string{"EXCEL"} })), "2", false)
	add("manage uninstall with a restart pending is not refused (the harness has no setup, so it fails later, not with exit 2)", mgr(action("uninstall", nil), withC2R(t, "c2r-ltsc2024.json", func(m map[string]any) { m["PendingReboot"] = "Windows servicing" })), "1", false)
	add("manage update while another install runs", mgr(action("update", nil), withC2R(t, "c2r-ltsc2024.json", func(m map[string]any) { m["OtherInstall"] = "setup" })), "2", false)
	add("manage uninstall of a product that is not installed", mgr(action("uninstall", func(m map[string]any) { m["products"] = []string{"VisioPro2024Volume"} }), have), "0", false)
	add("manage channel change across families", mgr(action("change_channel", func(m map[string]any) {
		m["products"] = []string{"O365ProPlusRetail"}
		m["channel"] = "Current"
	}), have), "2", false)
	add("manage pinned update on an unknown channel", mgr(action("update", func(m map[string]any) { m["version"] = "16.0.17932.20500" }), withC2R(t, "c2r-unknown-channel.json", nil)), "2", false)
	return cs
}
