package jobs

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/office"
)

// The Office install script (ADR-0105) is tested through its functions: the
// harness loads the script without its last two lines (the call to
// Invoke-OfficeMain and the exit), so nothing in the shipped text is
// switched off for a test, then prints one line per case.

const officeMainTail = "$officeResult = @(Invoke-OfficeMain $args)\nexit ([int]$officeResult[-1])\n"

// officeLib is the script's functions without the call that runs it.
func officeLib(t *testing.T) string {
	t.Helper()
	// PowerShell files are checked out with CRLF line ends (.gitattributes).
	script := strings.ReplaceAll(officeScript, "\r\n", "\n")
	if !strings.HasSuffix(script, officeMainTail) {
		t.Fatal("office.ps1 must end with the call to Invoke-OfficeMain and the exit, which the tests cut off")
	}
	return strings.TrimSuffix(script, officeMainTail)
}

func TestOfficeScriptSize(t *testing.T) {
	// 48 KiB for each file; the joined script with adminonly.ps1 must fit MaxJobBody (the jobs table allows 512 KiB for EasyRMM scripts).
	for name, n := range map[string]int{"office.ps1": len(officeBase), "office-manage.ps1": len(officeManage), "office-activate.ps1": len(officeActivate)} {
		if n > 48<<10 {
			t.Errorf("%s is %d bytes; the limit is %d", name, n, 48<<10)
		}
	}
	if n := len(adminOnlyScript + officeScript); n > MaxJobBody {
		t.Errorf("the joined script with adminonly.ps1 is %d bytes; the job body limit is %d", n, MaxJobBody)
	}
}

// officePwsh runs snippet after the script's functions in the given
// PowerShell and returns the CASE lines it printed.
func officePwsh(t *testing.T, shell, snippet string) map[string]string {
	t.Helper()
	dir := t.TempDir()
	file := filepath.Join(dir, "harness.ps1")
	body := "\xef\xbb\xbf" + officeLib(t) + "\n$script:PollSeconds = 1\n$script:SettleSeconds = 2\n" +
		"function Case([string]$Name, $Value) { Write-Output ('CASE ' + $Name + '=' + $Value) }\n" +
		"$fix = $env:OFFICE_FIXTURES\n" + snippet
	if err := os.WriteFile(file, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	fix, _ := filepath.Abs(filepath.Join("software", "testdata", "office"))
	cmd := exec.Command(shell, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", file)
	cmd.Env = append(os.Environ(), "OFFICE_FIXTURES="+fix)
	if strings.Contains(shell, "WindowsPowerShell") {
		// The runner's PSModulePath names PowerShell 7's modules, which
		// Windows PowerShell cannot load; the agent runs it with the system's.
		cmd.Env = append(cmd.Env, `PSModulePath=`+filepath.Join(os.Getenv("ProgramFiles"), `WindowsPowerShell\Modules`)+`;`+
			filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\Modules`))
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s: %v\n%s", shell, err, out)
	}
	got := map[string]string{}
	for _, l := range strings.Split(strings.ReplaceAll(string(out), "\r\n", "\n"), "\n") {
		if rest, ok := strings.CutPrefix(l, "CASE "); ok {
			k, v, _ := strings.Cut(rest, "=")
			got[k] = v
		} else if strings.TrimSpace(l) != "" {
			t.Logf("harness: %s", l)
		}
	}
	return got
}

func psBool(b bool) string {
	if b {
		return "True"
	}
	return "False"
}

// psq quotes s as a PowerShell single-quoted string.
func psq(s string) string { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

// officeReq is a request as the server sends it, with the fields a case changes.
func officeReq(mod func(m map[string]any)) string {
	m := map[string]any{
		"action": "install", "products": []string{"ProPlus2024Volume"}, "channel": "PerpetualVL2024", "edition": "64",
		"languages": []string{"en-us"}, "excludeApps": []string{}, "removeOld": "none", "acceptEula": true,
		"activation": map[string]any{"mode": "kms", "kmsHost": "", "kmsPort": 1688}, "timeoutSeconds": 14400,
	}
	if mod != nil {
		mod(m)
	}
	b, _ := json.Marshal(m)
	return string(b)
}

func officeAct(m map[string]any, mode, host string, port any) {
	m["activation"] = map[string]any{"mode": mode, "kmsHost": host, "kmsPort": port}
}

// officeFacts is what Get-OfficeFacts reads on a healthy Windows 11 computer.
func officeFacts(mod func(m map[string]any)) string {
	m := map[string]any{
		"Os":     map[string]any{"Build": 26100, "Server": false, "Ltsc": false, "Arch": "x64"},
		"FreeGB": 100, "MsiOffice": []string{}, "C2R": nil, "PendingReboot": "", "Running": []string{}, "OtherInstall": "",
	}
	if mod != nil {
		mod(m)
	}
	b, _ := json.Marshal(m)
	return string(b)
}

func officeOS(build int, server, ltsc bool, arch string) func(m map[string]any) {
	return func(m map[string]any) {
		m["Os"] = map[string]any{"Build": build, "Server": server, "Ltsc": ltsc, "Arch": arch}
	}
}

func officeFixture(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("software", "testdata", "office", name))
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(b))
}

// withC2R installs the Click-to-Run registry dump (a fixture) on the facts.
func withC2R(t *testing.T, fixture string, extra func(m map[string]any)) func(m map[string]any) {
	var c any
	if err := json.Unmarshal([]byte(officeFixture(t, fixture)), &c); err != nil {
		t.Fatal(err)
	}
	return func(m map[string]any) {
		m["C2R"] = c
		if extra != nil {
			extra(m)
		}
	}
}

type officeCase struct {
	name, expr, want string
	// contains: want is a part of the result, not all of it.
	contains bool
}

// officeCases are the cases every PowerShell runs: pure functions, fixtures.
func officeCases(t *testing.T) []officeCase {
	var cs []officeCase
	add := func(name, expr, want string, contains bool) { cs = append(cs, officeCase{name, expr, want, contains}) }

	// Request validation: hostile input is refused before it can reach XML.
	req := func(mod func(m map[string]any)) string {
		return "Test-OfficeRequest (ConvertFrom-OfficeArgument " + psq(officeReq(mod)) + ")"
	}
	valid := []struct {
		name string
		mod  func(m map[string]any)
	}{
		{"valid ltsc kms host", func(m map[string]any) { officeAct(m, "kms", "kms.example.test", 1688) }},
		{"valid ltsc kms ipv4", func(m map[string]any) { officeAct(m, "kms", "10.0.0.5", 1688) }},
		{"valid ltsc dns discovery", nil},
		{"valid m365", func(m map[string]any) {
			m["products"] = []string{"O365ProPlusEEANoTeamsRetail", "VisioPro2024Volume"}
			m["channel"] = "MonthlyEnterprise"
			officeAct(m, "kms", "", 0)
		}},
		{"valid m365 signin shared", func(m map[string]any) {
			m["products"] = []string{"O365BusinessRetail"}
			m["channel"] = "Current"
			m["shared"] = true
			officeAct(m, "signin", "", 0)
		}},
		{"valid pinned version", func(m map[string]any) { m["version"] = "16.0.17932.20500" }},
	}
	for _, v := range valid {
		add(v.name, req(v.mod), "", false)
	}
	badHost := []string{"a\n", "a\nb", "-evil", ".evil", "kms.example.test.", "a b", "a;calc", `"><Property`, "$(calc)", "[::1]", "::1", "http://x", "a/b", "a..b", "host:1688", strings.Repeat("a", 254), "ｋms.example.test"}
	for i, h := range badHost {
		h := h
		add(fmt.Sprintf("bad kms host %d", i), req(func(m map[string]any) { officeAct(m, "kms", h, 1688) }), "The KMS host is not a valid host name or IPv4 address.", false)
	}
	for _, p := range []any{-1, 70000, "x"} {
		p := p
		add(fmt.Sprintf("bad kms port %v", p), req(func(m map[string]any) { officeAct(m, "kms", "kms.example.test", p) }), "The KMS port is not valid.", false)
	}
	bad := []struct {
		name, want string
		mod        func(m map[string]any)
	}{
		{"unicode digits in version", "version is not valid", func(m map[string]any) { m["version"] = "16.0.１７９３２.20500" }},
		{"version with newline", "version is not valid", func(m map[string]any) { m["version"] = "16.0.17932.20500\n" }},
		{"version words", "version is not valid", func(m map[string]any) { m["version"] = "latest" }},
		{"unknown product", "not one EasyRMM knows", func(m map[string]any) { m["products"] = []string{"ProPlus2024Volume\"><Add"} }},
		{"no product", "one to six", func(m map[string]any) { m["products"] = []string{} }},
		{"two suites", "at most one", func(m map[string]any) { m["products"] = []string{"ProPlus2024Volume", "Standard2024Volume"} }},
		{"two visio", "at most one", func(m map[string]any) { m["products"] = []string{"VisioPro2024Volume", "VisioStd2024Volume"} }},
		{"channel unknown", "channel is not one", func(m map[string]any) { m["channel"] = "BetaChannel" }},
		{"channel of another family", "does not belong", func(m map[string]any) { m["channel"] = "Current" }},
		{"edition", "32-bit or 64-bit", func(m map[string]any) { m["edition"] = "128" }},
		{"language injection", "language code", func(m map[string]any) { m["languages"] = []string{`en-us"><Property Name="x`} }},
		{"language newline", "language code", func(m map[string]any) { m["languages"] = []string{"en-us\n"} }},
		{"exclude app", "leave out", func(m map[string]any) { m["excludeApps"] = []string{"Excel; calc"} }},
		{"exclude app case", "leave out", func(m map[string]any) { m["excludeApps"] = []string{"excel"} }},
		{"removeOld", "old-Office", func(m map[string]any) { m["removeOld"] = "all" }},
		{"mode", "activation mode", func(m map[string]any) { officeAct(m, "mak", "", 0) }},
		{"kms with subscription", "only for volume", func(m map[string]any) {
			m["products"] = []string{"O365ProPlusRetail"}
			m["channel"] = "Current"
			officeAct(m, "kms", "", 0)
		}},
		{"shared with ltsc", "Shared computer", func(m map[string]any) { m["shared"] = true }},
		{"host without kms", "only for KMS", func(m map[string]any) { officeAct(m, "signin", "kms.example.test", 1688) }},
		{"no eula", "licence terms", func(m map[string]any) { m["acceptEula"] = false }},
		{"other action", "not one this script runs", func(m map[string]any) { m["action"] = "reinstall" }},
	}
	for _, b := range bad {
		add("refuse "+b.name, req(b.mod), b.want, true)
	}
	add("hostile shell text", "Test-OfficeRequest (ConvertFrom-OfficeArgument '{\"action\":\"install\",\"products\":[\"$(calc)\"],\"channel\":\"; calc\"}')", "not one EasyRMM knows", true)

	// The argument may be JSON or base64 of it, and nothing else.
	r := officeReq(nil)
	add("base64 request", "(ConvertFrom-OfficeArgument "+psq(base64.StdEncoding.EncodeToString([]byte(r)))+").Products -join ','", "ProPlus2024Volume", false)
	add("json request", "(ConvertFrom-OfficeArgument "+psq(r)+").Channel", "PerpetualVL2024", false)
	add("garbage argument", "try { ConvertFrom-OfficeArgument '@@@' } catch { $_.Exception.Message }", "The request is neither JSON nor base64 of JSON.", false)

	// configuration.xml: golden files, and values that stay inside their attributes.
	cfg := func(mod func(m map[string]any), plan string) string {
		return "New-OfficeConfigXml (ConvertFrom-OfficeArgument " + psq(officeReq(mod)) + ") " + plan
	}
	golden := func(name, file, expr string) {
		add(name, expr, officeFixture(t, file), false)
	}
	golden("xml ltsc2024 with visio", "config-ltsc2024.xml", cfg(func(m map[string]any) {
		m["products"] = []string{"ProPlus2024Volume", "VisioPro2024Volume"}
		m["languages"] = []string{"en-us", "de-de"}
		m["excludeApps"] = []string{"Groove", "Lync"}
	}, "$null"))
	golden("xml m365 shared eea pinned", "config-m365-shared.xml", cfg(func(m map[string]any) {
		m["products"] = []string{"O365ProPlusEEANoTeamsRetail"}
		m["channel"] = "MonthlyEnterprise"
		m["edition"] = "32"
		m["languages"] = []string{}
		m["version"] = "16.0.20527.20194"
		m["shared"] = true
		m["closeApps"] = true
		officeAct(m, "signin", "", 0)
	}, "$null"))
	golden("xml add mode", "config-addmode.xml", cfg(func(m map[string]any) {
		m["products"] = []string{"VisioPro2024Volume"}
	}, "@{ AddMode = $true; Channel = 'PerpetualVL2024'; Edition = '64' }"))
	golden("xml remove both", "config-remove-both.xml", "New-OfficeRemoveXml (ConvertFrom-OfficeArgument "+psq(officeReq(func(m map[string]any) { m["removeOld"] = "both" }))+")")
	add("xml hostile language stays a value", "$x = [xml](New-OfficeConfigXml @{ Products = @('ProPlus2024Volume'); Languages = @('a\"><Property Name=\"x'); ExcludeApps = @(); Edition = '64'; Channel = 'PerpetualVL2024'; Version = ''; Shared = $false; CloseApps = $false } $null); "+
		"'{0}|{1}' -f @($x.Configuration.Property).Count, $x.Configuration.Add.Product.Language.ID", "1|a\"><Property Name=\"x", false)

	// The support matrix equals the server's table (office.Support), cell by cell.
	type osCell struct {
		build        int
		server, ltsc bool
		arch         string
	}
	cells := []osCell{{22631, false, false, "x64"}, {26100, false, true, "x64"}, {19045, false, false, "x64"}, {19044, false, true, "x64"}, {17763, false, true, "x64"},
		{10240, false, true, "x64"}, {10240, false, false, "x64"}, {14393, true, false, "x64"}, {17763, true, false, "x64"}, {20348, true, false, "x64"},
		{26100, true, false, "x64"}, {20349, true, false, "x64"}, {9600, false, false, "x64"}, {22631, false, false, "arm64"}, {19045, false, false, "arm64"},
		{22631, false, false, "x86"}}
	for _, fam := range office.Families {
		for _, c := range cells {
			for _, ed := range []string{"32", "64"} {
				v := office.Check(fam, office.OS{Server: c.server, LTSC: c.ltsc, Build: c.build, Arch: c.arch}, ed)
				want := psBool(v.Allowed) + "|" + psBool(v.Note != "")
				expr := fmt.Sprintf("$v = Test-OfficeSupport %s @{ Build = %d; Server = $%v; Ltsc = $%v; Arch = %s } %s; '{0}|{1}' -f $v.Allowed, ($v.Note -ne '')",
					psq(string(fam)), c.build, c.server, c.ltsc, psq(c.arch), psq(ed))
				add(fmt.Sprintf("support %s %d server=%v ltsc=%v %s %s", fam, c.build, c.server, c.ltsc, c.arch, ed), expr, want, false)
			}
		}
	}

	// Pre-checks: each refusal, and the case that goes through.
	pre := func(rm func(m map[string]any), fm func(m map[string]any)) string {
		return "(Test-OfficePreflight (ConvertFrom-OfficeArgument " + psq(officeReq(rm)) + ") (" + psq(officeFacts(fm)) + " | ConvertFrom-Json)) -join ' / '"
	}
	add("preflight clean", pre(nil, nil), "", false)
	add("preflight ltsc2024 on server 2019", pre(nil, officeOS(17763, true, false, "x64")), "not supported", true)
	add("preflight unknown build", pre(nil, officeOS(9600, false, false, "x64")), "Windows version (build 9600)", true)
	add("preflight low disk", pre(nil, func(m map[string]any) { m["FreeGB"] = 5 }), "needs at least 10 GB", true)
	add("preflight disk with visio", pre(func(m map[string]any) { m["products"] = []string{"ProPlus2024Volume", "VisioPro2024Volume"} }, func(m map[string]any) { m["FreeGB"] = 12 }), "needs at least 13 GB", true)
	add("preflight pending reboot is no refusal", pre(nil, func(m map[string]any) { m["PendingReboot"] = "Windows servicing" }), "", false)
	add("preflight another install", pre(nil, func(m map[string]any) { m["OtherInstall"] = "OfficeC2RClient" }), "Another Office install is running", true)
	add("preflight apps running", pre(nil, func(m map[string]any) { m["Running"] = []string{"WINWORD", "EXCEL"} }), "Office apps are open (WINWORD, EXCEL)", true)
	add("preflight apps running but closing", pre(func(m map[string]any) { m["closeApps"] = true }, func(m map[string]any) { m["Running"] = []string{"WINWORD"} }), "", false)
	add("preflight arm64 on windows 10", pre(func(m map[string]any) {
		m["products"] = []string{"ProPlus2021Volume"}
		m["channel"] = "PerpetualVL2021"
	}, officeOS(19044, false, true, "arm64")), "Arm-based", true)

	// The already-installed matrix: one case per cell.
	plan := func(rm func(m map[string]any), fm func(m map[string]any)) string {
		return "$p = Resolve-OfficePlan (ConvertFrom-OfficeArgument " + psq(officeReq(rm)) + ") (" + psq(officeFacts(fm)) + " | ConvertFrom-Json); '{0}|{1}|{2}' -f $p.Kind, $p.AddMode, $p.RemoveFirst"
	}
	m365 := func(m map[string]any) {
		m["products"] = []string{"O365ProPlusRetail"}
		m["channel"] = "Current"
		officeAct(m, "signin", "", 0)
	}
	add("plan fresh", plan(nil, nil), "proceed|False|False", false)
	add("plan msi refused", plan(nil, func(m map[string]any) { m["MsiOffice"] = []string{"Microsoft Office Professional Plus 2016"} }), "refuse|False|False", false)
	add("plan msi removed", plan(func(m map[string]any) { m["removeOld"] = "msi" }, func(m map[string]any) { m["MsiOffice"] = []string{"Microsoft Office Professional Plus 2016"} }), "proceed|False|True", false)
	add("plan msi with c2r only still refused", plan(func(m map[string]any) { m["removeOld"] = "c2r" }, func(m map[string]any) { m["MsiOffice"] = []string{"Office 2013"} }), "refuse|False|True", false)
	add("plan m365 present, ltsc wanted", plan(nil, withC2R(t, "c2r-m365.json", nil)), "refuse|False|False", false)
	add("plan m365 present, ltsc wanted, c2r removed", plan(func(m map[string]any) { m["removeOld"] = "c2r" }, withC2R(t, "c2r-m365.json", nil)), "proceed|False|True", false)
	add("plan m365 present, ltsc wanted, both removed", plan(func(m map[string]any) { m["removeOld"] = "both" }, withC2R(t, "c2r-m365.json", nil)), "proceed|False|True", false)
	add("plan ltsc present, m365 wanted", plan(m365, withC2R(t, "c2r-ltsc2024.json", nil)), "refuse|False|False", false)
	add("plan same everything", plan(func(m map[string]any) { m["excludeApps"] = []string{"Groove", "Lync"} }, withC2R(t, "c2r-ltsc2024.json", nil)), "already|False|False", false)
	add("plan same but excluded apps differ", plan(nil, withC2R(t, "c2r-ltsc2024.json", nil)), "refuse|False|False", false)
	add("plan same products, other channel", plan(func(m map[string]any) {
		m["products"] = []string{"O365ProPlusRetail"}
		m["channel"] = "MonthlyEnterprise"
		officeAct(m, "signin", "", 0)
	}, withC2R(t, "c2r-m365.json", nil)), "refuse|False|False", false)
	add("plan same products, other bitness", plan(func(m map[string]any) { m["edition"] = "32"; m["excludeApps"] = []string{"Groove", "Lync"} }, withC2R(t, "c2r-ltsc2024.json", nil)), "refuse|False|False", false)
	add("plan add visio to installed suite", plan(func(m map[string]any) {
		m["products"] = []string{"VisioPro2024Volume"}
	}, withC2R(t, "c2r-ltsc2024.json", nil)), "proceed|True|False", false)
	add("plan add visio in the other bitness", plan(func(m map[string]any) {
		m["products"] = []string{"VisioPro2024Volume"}
		m["edition"] = "32"
	}, withC2R(t, "c2r-ltsc2024.json", nil)), "refuse|False|False", false)
	add("plan m365 same", plan(m365, withC2R(t, "c2r-m365.json", nil)), "already|False|False", false)
	add("plan unknown channel", plan(m365, withC2R(t, "c2r-unknown-channel.json", nil)), "refuse|False|False", false)

	// Exit codes.
	out := func(timed bool, exit string, installed []string, mode string, licensed bool) string {
		ids := "@()"
		if len(installed) > 0 {
			ids = "@('" + strings.Join(installed, "','") + "')"
		}
		return fmt.Sprintf("$o = Get-OfficeOutcome @{ TimedOut = $%v; SetupExit = %s; Requested = @('ProPlus2024Volume'); Installed = %s; Mode = %s; KmsHost = 'kms.example.test'; Licensed = $%v }; '{0}|{1}' -f $o.Code, $o.Message",
			timed, exit, ids, psq(mode), licensed)
	}
	add("exit 0 done", out(false, "0", []string{"ProPlus2024Volume"}, "kms", true), "0|Office is installed.", false)
	add("exit 0 restart needed by setup", out(false, "3010", []string{"ProPlus2024Volume"}, "signin", false), "0|Office is installed. Restart the computer to finish.", false)
	add("exit 0 restart needed (1641)", out(false, "1641", []string{"ProPlus2024Volume"}, "signin", false), "0|Office is installed. Restart the computer to finish.", false)
	// A restart marker never refuses a job: setup runs, and the restart is named only when setup fails.
	outP := func(exit string, installed []string) string {
		ids := "@()"
		if len(installed) > 0 {
			ids = "@('" + strings.Join(installed, "','") + "')"
		}
		return fmt.Sprintf("$o = Get-OfficeOutcome @{ TimedOut = $false; SetupExit = %s; Requested = @('ProPlus2024Volume'); Installed = %s; Mode = 'signin'; Licensed = $true; Pending = $true }; '{0}|{1}' -f $o.Code, $o.Message", exit, ids)
	}
	add("restart pending, setup succeeded", outP("0", []string{"ProPlus2024Volume"}), "0|Office is installed.", false)
	add("restart pending, setup failed", outP("17002", nil), "1|Office setup failed (code 17002). A restart is pending on this computer. Restart it, then try again.", false)
	add("restart pending, setup asks for restart", outP("3010", []string{"ProPlus2024Volume"}), "0|Office is installed. Restart the computer to finish.", false)
	add("exit 0 signin", out(false, "0", []string{"ProPlus2024Volume"}, "signin", false), "0|Office is installed.", false)
	add("exit 1 odt exit zero but product missing", out(false, "0", nil, "kms", true), "1|Office setup finished (exit 0) but ProPlus2024Volume is not installed.", false)
	add("exit 1 odt failed", out(false, "17002", []string{"Other"}, "kms", true), "1|", true)
	add("exit 4 not activated", out(false, "0", []string{"ProPlus2024Volume"}, "kms", false), "4|Office is installed but not activated against KMS host kms.example.test", true)
	add("exit 5 still running", out(true, "$null", nil, "kms", true), "5|Office is still installing in the background; run Install again to check.", false)
	add("exit 5 beats a missing product", out(true, "$null", []string{"ProPlus2024Volume"}, "kms", false), "5|", true)

	// ODT: redirects, versions, the activation report.
	for _, c := range []struct{ to, want string }{
		{"https://download.microsoft.com/download/x/officedeploymenttool.exe", ""},
		{"https://www.microsoft.com/download/details.aspx?id=49117", ""},
		{"http://download.microsoft.com/x.exe", "is not https"},
		{"https://evil.example/officedeploymenttool.exe", "is not a Microsoft download host"},
		{"https://download.microsoft.com.evil.example/x.exe", "is not a Microsoft download host"},
		{"https://user@evil.example/x.exe", "is not a Microsoft download host"},
		{"ftp://download.microsoft.com/x.exe", "is not https"},
		{"/relative", "redirect:"},
	} {
		add("redirect "+c.to, "Test-OdtRedirect "+psq(c.to), c.want, c.want != "")
	}
	add("odt page url, escaped JSON first", "Find-OdtExeUrl (Get-Content -Raw -LiteralPath (Join-Path $fix 'odt-page.html'))",
		"https://download.microsoft.com/download/6/c/3/6c3f2c5f-0000-0000-0000-000000000000/officedeploymenttool_20527-20150.exe", false)
	add("odt page without the tool", "$null -eq (Find-OdtExeUrl '<html><a href=\"https://evil.example/officedeploymenttool_1.exe\">x</a></html>')", "True", false)
	add("odt page url is checked as a redirect", "Test-OdtRedirect (Find-OdtExeUrl 'x https://download.microsoft.com/download/a/officedeploymenttool_1-2.exe y')", "", false)
	for _, c := range []struct{ v, want string }{
		{"16.0.20527.20150", ""}, {"16.0.19000.0", ""}, {"16.0.18827.20164", "older than"}, {"15.0.4569.1506", "older than"}, {"", "no version"}, {"garbage", "no version"},
	} {
		add("odt version "+c.v, "Test-OdtVersion "+psq(c.v), c.want, c.want != "")
	}
	// The uploaded Office Deployment Tool (WP-O6): found only as odt-*.exe in the run's inputs folder.
	add("odt uploaded: no inputs folder", "$env:EASYRMM_JOB_INPUTS = $null; $null -eq (Get-OdtUploaded)", "True", false)
	add("odt uploaded: only a file named odt-*.exe counts",
		"$d = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $d; $env:EASYRMM_JOB_INPUTS = $d; "+
			"Set-Content -LiteralPath (Join-Path $d 'other.exe') 'MZ'; $none = $null -eq (Get-OdtUploaded); "+
			"Set-Content -LiteralPath (Join-Path $d 'odt-abc123.exe') 'MZ'; $found = Split-Path -Leaf (Get-OdtUploaded); "+
			"Remove-Item -LiteralPath $d -Recurse -Force; $env:EASYRMM_JOB_INPUTS = $null; '{0}|{1}' -f $none, $found", "True|odt-abc123.exe", false)
	add("odt uploaded chosen but not delivered", "$env:EASYRMM_JOB_INPUTS = $null; Get-OdtSetup (Join-Path ([IO.Path]::GetTempPath()) 'x') 'uploaded'",
		"ERROR The uploaded Office Deployment Tool was chosen, but this computer did not receive it.", false)
	add("odt source read from the request", "(ConvertFrom-OfficeArgument "+psq(officeReq(func(m map[string]any) { m["odtSource"] = "uploaded" }))+").OdtSource", "uploaded", false)
	add("odt source empty by default", "(ConvertFrom-OfficeArgument "+psq(officeReq(nil))+").OdtSource", "", false)
	ospp := func(file string) string {
		return "(Read-OsppStatus (Get-Content -Raw -LiteralPath (Join-Path $fix " + psq(file) + ")))"
	}
	add("ospp licensed", "$s = "+ospp("ospp-licensed.txt")+"; '{0}|{1}|{2}|{3}' -f $s.Licensed, $s.Status, $s.Last5, $s.Kms", "True|LICENSED|7XXXX|kms.example.test:1688", false)
	add("ospp notifications", "$s = "+ospp("ospp-notifications.txt")+"; '{0}|{1}|{2}|{3}' -f $s.Licensed, $s.Status, $s.Last5, $s.Kms", "False|NOTIFICATIONS|7XXXX|kms.example.test:1688", false)
	add("ospp add-on in grace is not confirmed", "$s = "+ospp("ospp-addon-unlicensed.txt")+"; '{0}|{1}' -f $s.Licensed, @($s.Blocks).Count", "False|2", false)
	add("ospp empty", "(Read-OsppStatus '').Licensed", "False", false)

	// Channels read from the installed Office's CDN folder.
	add("channel from cdn upper case", "Get-OfficeChannelFromCdn 'http://officecdn.microsoft.com/pr/7983BAC0-E531-40CF-BE00-FD24FE66619C'", "PerpetualVL2024", false)
	add("channel from cdn unknown", "Get-OfficeChannelFromCdn 'http://officecdn.microsoft.com/pr/x'", "", false)
	cs = append(cs, officeFix31Cases(plan, func(f string) func(m map[string]any) { return withC2R(t, f, nil) }, officeFacts)...)
	return append(cs, officeManageCases(t)...)
}

func runOfficeCases(t *testing.T, shell string) {
	t.Helper()
	cs := officeCases(t)
	var sb strings.Builder
	for i, c := range cs {
		fmt.Fprintf(&sb, "try { Case %s $(%s) } catch { Case %s ('ERROR ' + $_.Exception.Message) }\n", psq(fmt.Sprint("c", i)), c.expr, psq(fmt.Sprint("c", i)))
	}
	got := officePwsh(t, shell, sb.String())
	for i, c := range cs {
		g, ok := got[fmt.Sprint("c", i)]
		switch {
		case !ok:
			t.Errorf("%s: no result", c.name)
		case c.contains && !strings.Contains(g, c.want):
			t.Errorf("%s: got %q, want it to contain %q", c.name, g, c.want)
		case !c.contains && g != c.want:
			t.Errorf("%s: got %q, want %q", c.name, g, c.want)
		}
	}
}

// TestOfficeScriptPwsh runs the cases in PowerShell 7 wherever it is
// installed (Linux or Windows). The Windows run in Windows PowerShell 5.1,
// the interpreter the agent uses, is TestOfficeScriptOnWindows.
func TestOfficeScriptPwsh(t *testing.T) {
	pwsh, err := exec.LookPath("pwsh")
	if err != nil {
		t.Skip("PowerShell 7 (pwsh) is not installed")
	}
	runOfficeCases(t, pwsh)
}
