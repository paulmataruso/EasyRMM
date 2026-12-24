package trmmimport

import (
	"encoding/json"
	"net/netip"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/google/uuid"
)

func mustAddr(t *testing.T, s string) netip.Addr {
	t.Helper()
	a, err := netip.ParseAddr(s)
	if err != nil {
		t.Fatal(err)
	}
	return a
}

// The answers below are written from TRMM 1.6.1's serializers
// (agents/serializers.py AgentTableSerializer and AgentSerializer,
// clients/serializers.py), with invented data, extra fields, missing fields and
// values of the wrong type: the parser keeps what it can read.

const agentListFixture = `[
 {"agent_id":"AgentxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxXX1","hostname":"WS-01","site_name":"Main Office","client_name":"Contoso",
  "monitoring_type":"workstation","description":"","needs_reboot":false,"pending_actions_count":0,"status":"online",
  "overdue_text_alert":false,"last_seen":"2026-12-20T10:15:00.123456Z","boot_time":1734689700.0,
  "checks":{"total":3,"passing":3},"maintenance_mode":false,"logged_username":"alice","italic":false,"policy":null,
  "plat":"windows","goarch":"amd64","has_patches_pending":true,"version":"2.8.0",
  "operating_system":"Microsoft Windows 11 Pro, 64 bit v23H2 (build 22631.4602)","public_ip":"198.51.100.7",
  "cpu_model":["Intel(R) Core(TM) i5-1145G7"],"graphics":"Intel Iris Xe","local_ips":"10.1.2.3, fe80::1","make_model":"Contoso Laptop 5",
  "physical_disks":["NVMe 512GB"],"custom_fields":[{"field":1,"value":"x"}],"serial_number":"SN-WS-0001","a_field_from_later":{"x":1}},
 {"agent_id":"AgentxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxXX2","hostname":"LNX-01","plat":"linux","goarch":"arm64","status":"overdue",
  "monitoring_type":"server","serial_number":12345678,"last_seen":null},
 {"agent_id":"AgentxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxXX3","hostname":["not","a","name"],"plat":"darwin"},
 "not an agent",
 42
]`

const agentDetailFixture = `{
 "winupdatepolicy":[{"id":7,"critical":"inherit"}],"status":"online","cpu_model":["AMD EPYC"],"graphics":"","local_ips":"10.1.2.4",
 "make_model":"Contoso Server","physical_disks":[],"serial_number":"SN-SRV-0002","custom_fields":[],"patches_last_installed":null,
 "last_seen":"2026-12-20T10:15:00Z","applied_policies":{"agent_policy":null},"effective_patch_policy":{"id":3,"critical":"approve",
 "important":"manual","moderate":"manual","low":"ignore","other":"inherit","run_time_frequency":"daily","run_time_days":[0,1]},
 "alert_template":null,"timezone":"Europe/London","site":"11","client":"Contoso","site_name":"Main Office","agent_id":"AgentxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxXX2",
 "hostname":"SRV-01","monitoring_type":"server","plat":"windows","goarch":"amd64",
 "operating_system":"Microsoft Windows Server 2019 Standard, 64 bit v1809 (build 17763.6532)","services":[{"name":"x"}],"wmi_detail":{"cpu":[[{}]]}
}`

const clientsFixture = `[
 {"id":1,"name":"Contoso","sites":[{"id":11,"name":"Main Office","client":1,"client_name":"Contoso","agent_count":"6","custom_fields":[]},
   {"id":"12","name":"Warehouse","client":1,"agent_count":2.0},{"name":"no id"}],"custom_fields":[],"agent_count":8,"failing_checks":{}},
 {"id":2,"name":"Fabrikam","sites":null,"agent_count":0},
 {"id":3,"name":"Northwind"}
]`

func TestTolerantParser(t *testing.T) {
	var list listOf[TRMMAgent]
	if err := json.Unmarshal([]byte(agentListFixture), &list); err != nil {
		t.Fatal(err)
	}
	if len(list.items) != 3 {
		t.Fatalf("%d agents: %+v", len(list.items), list.items)
	}
	a := list.items[0]
	if a.Hostname != "WS-01" || a.Plat != "windows" || a.SerialNumber != "SN-WS-0001" || a.MonitoringType != "workstation" || parseTime(a.LastSeen) == nil {
		t.Errorf("first %+v", a)
	}
	b := list.items[1]
	if b.SerialNumber != "12345678" || b.Status != "overdue" || parseTime(b.LastSeen) != nil || b.OperatingSystem != "" {
		t.Errorf("second %+v", b)
	}
	if list.items[2].Hostname != "" || list.items[2].Plat != "darwin" {
		t.Errorf("third %+v", list.items[2])
	}

	var d TRMMAgentDetail
	if err := json.Unmarshal([]byte(agentDetailFixture), &d); err != nil {
		t.Fatal(err)
	}
	if d.SiteID != 11 || d.Timezone != "Europe/London" || d.PatchPolicy == nil || !d.PatchPolicy.Approves() || d.PatchPolicy.RunTimeFrequency != "daily" {
		t.Errorf("detail %+v", d)
	}

	var clients listOf[TRMMClient]
	if err := json.Unmarshal([]byte(clientsFixture), &clients); err != nil {
		t.Fatal(err)
	}
	c := clients.items
	if len(c) != 3 || len(c[0].Sites) != 3 || c[0].Sites[0].AgentCount != 6 || c[0].Sites[1].ID != 12 || c[0].Sites[1].AgentCount != 2 ||
		c[0].Sites[2].ID != 0 || len(c[1].Sites) != 0 || c[2].Sites != nil {
		t.Errorf("clients %+v", c)
	}

	// The top level must be a list.
	if err := json.Unmarshal([]byte(`{"detail":"x"}`), &clients); err == nil {
		t.Error("an object was read as a list")
	}
	var di DashInfo
	if err := json.Unmarshal([]byte(`{"trmm_version":"1.6.1","latest_trmm_ver":"1.6.1","x":[1]}`), &di); err != nil || di.Version != "1.6.1" {
		t.Errorf("dashinfo %+v %v", di, err)
	}
	if err := json.Unmarshal([]byte(`{"trmm_version":null}`), &di); err != nil || di.Version != "" {
		t.Errorf("null version %+v %v", di, err)
	}
	var n flexInt
	for in, want := range map[string]int64{`7`: 7, `"7"`: 7, `7.0`: 7, `7.5`: 0, `"x"`: 0, `null`: 0, `{}`: 0, `true`: 0} {
		if err := n.UnmarshalJSON([]byte(in)); err != nil || int64(n) != want {
			t.Errorf("flexInt(%s) = %d, %v", in, n, err)
		}
	}
}

func TestPatchPolicy(t *testing.T) {
	var p *PatchPolicy
	if p.Approves() {
		t.Error("no policy approves")
	}
	p = &PatchPolicy{Critical: "manual", Important: "ignore", Moderate: "inherit", Low: "manual", Other: "manual"}
	if p.Approves() {
		t.Error("a manual policy approves")
	}
	p.Other = " Approve "
	if !p.Approves() {
		t.Error("an approving policy does not")
	}
}

func TestScriptAnswer(t *testing.T) {
	for in, want := range map[string]ScriptAnswer{
		`"timeout"`:  {Word: "timeout"},
		`"natsdown"`: {Word: "natsdown"},
		`{"stdout":"ok\n","stderr":"","retcode":0,"execution_time":"1.2500","id":3}`: {Stdout: "ok\n", HasCode: true, ExecTime: 1.25},
		`{"stdout":"","stderr":"boom","retcode":"1","execution_time":2}`:             {Stderr: "boom", Retcode: 1, HasCode: true, ExecTime: 2},
		`{"stdout":"x","retcode":null}`:                                              {Stdout: "x"},
	} {
		var a ScriptAnswer
		if err := json.Unmarshal([]byte(in), &a); err != nil || a != want {
			t.Errorf("%s: %+v, %v", in, a, err)
		}
	}
	var a ScriptAnswer
	if err := json.Unmarshal([]byte(`[1]`), &a); err == nil {
		t.Error("a list was read")
	}
}

func TestMovable(t *testing.T) {
	for _, c := range []struct {
		plat, arch, os string
		platform       string
		reason         string
		look           bool
	}{
		{"windows", "amd64", win11, PlatformWindows, "", false},
		{"windows", "amd64", win2019, PlatformWindows, "", false},
		{"windows", "amd64", "Microsoft Windows Server 2016 Datacenter, 64 bit v1607 (build 14393.7515)", PlatformWindows, "", false},
		{"windows", "arm64", "Microsoft Windows 11 Pro, v23H2 (build 22631.4602)", PlatformWindows, "", false},
		{"windows", "386", "Microsoft Windows 10 Pro, 64 bit v22H2 (build 19045.5247)", PlatformWindows, "", false},
		{"windows", "386", win10x, "", ReasonWindows32, false},
		{"windows", "386", "", "", ReasonWindows32, false},
		{"windows", "amd64", win7, "", ReasonOlderWindows, false},
		{"windows", "amd64", "Microsoft Windows Server 2012 R2 Standard, 64 bit", "", ReasonOlderWindows, false},
		{"windows", "amd64", "Microsoft Windows 10 Enterprise LTSC", PlatformWindows, "", false},
		{"windows", "mips", win11, "", ReasonWindowsArch, false},
		{"windows", "amd64", "Something", "", ReasonUnknownWindows, true},
		{"Linux", "arm", ubuntu, PlatformLinux, "", false},
		{"darwin", "arm64", macos, "", ReasonMacOS, false},
		{"freebsd", "amd64", "FreeBSD 14", "", ReasonUnknownPlatform, true},
		{"", "", "", "", ReasonUnknownPlatform, true},
	} {
		p, r, look := Movable(c.plat, c.arch, c.os)
		if p != c.platform || r != c.reason || look != c.look {
			t.Errorf("Movable(%q, %q, %q) = %q, %q, %v", c.plat, c.arch, c.os, p, r, look)
		}
	}
}

func TestSortComputer(t *testing.T) {
	base := sortInput{plat: "windows", goarch: "amd64", osText: win11, hostname: "WS-01", serial: "SN-WS-0001", status: "online"}
	with := func(f func(*sortInput)) sortInput { in := base; f(&in); return in }
	for _, c := range []struct {
		in     sortInput
		sort   Sort
		reason string
	}{
		{base, SortCanMove, ""},
		{with(func(in *sortInput) { in.plat = "darwin" }), SortStays, ReasonMacOS},
		{with(func(in *sortInput) { in.plat = "darwin"; in.already = true }), SortStays, ReasonMacOS},
		{with(func(in *sortInput) { in.osText = "?" }), SortNeedsLook, ReasonUnknownWindows},
		{with(func(in *sortInput) { in.already = true; in.status = "offline" }), SortAlready, ""},
		{with(func(in *sortInput) { in.hostname = "WS|01" }), SortNeedsLook, ReasonPipeInName},
		{with(func(in *sortInput) { in.serial = "To Be Filled By O.E.M." }), SortNeedsLook, ReasonJunkSerial},
		{with(func(in *sortInput) { in.serial = "" }), SortNeedsLook, ReasonJunkSerial},
		{with(func(in *sortInput) { in.serial = "0000000" }), SortNeedsLook, ReasonJunkSerial},
		{with(func(in *sortInput) { in.duplicateSerial = true }), SortNeedsLook, ReasonDuplicateSerial},
		{with(func(in *sortInput) { in.hostTwoSites = true }), SortNeedsLook, ReasonHostTwoSites},
		{with(func(in *sortInput) { in.status = "offline" }), SortOffline, ReasonOffline},
		{with(func(in *sortInput) { in.status = "Overdue" }), SortOffline, ReasonOverdue},
		{with(func(in *sortInput) { in.plat = "linux"; in.osText = ubuntu }), SortCanMove, ""},
	} {
		s, r := sortComputer(c.in)
		if s != c.sort || r != c.reason {
			t.Errorf("%+v: %s %s; want %s %s", c.in, s, r, c.sort, c.reason)
		}
	}
	if NormalHost(" WS-01.corp.example.com ") != "ws-01" || NormalSerial(" sn  ws 1 ") != "SN WS 1" {
		t.Error("normalizing")
	}
}

const testToken = "ert_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCd"

func TestInstallerBodies(t *testing.T) {
	plain := Address{URL: "https://rmm.example.net/"}
	pinned := Address{URL: "https://10.1.2.3:8443", KeyPin: strings.Repeat("AB", 32), CurlPin: "sha256//" + strings.Repeat("A", 43) + "="}
	for _, c := range []struct {
		platform string
		a        Address
		shell    string
		has      []string
	}{
		{PlatformWindows, plain, "powershell", []string{"$env:EASYRMM_TOKEN = '" + testToken + "'", "DownloadString('https://rmm.example.net/api/agent/v1/install.ps1')",
			"[scriptblock]::Create($i)", "exit 1", "Remove-Item Env:EASYRMM_TOKEN"}},
		{PlatformWindows, pinned, "powershell", []string{"-eq '" + pinned.KeyPin + "'", "ServerCertificateValidationCallback = $null", "https://10.1.2.3:8443/api/agent/v1/install.ps1"}},
		{PlatformLinux, plain, "shell", []string{"#!/bin/sh\n", "EASYRMM_TOKEN='" + testToken + "'", "export EASYRMM_TOKEN", "--proto '=https'", "wget -q --https-only",
			`"$SERVER/api/agent/v1/install.sh"`, `sh "$TMP"`}},
		{PlatformLinux, pinned, "shell", []string{"--pinnedpubkey '" + pinned.CurlPin + "'", "--insecure"}},
	} {
		shell, body, err := InstallerBody(c.platform, c.a, testToken)
		if err != nil || shell != c.shell {
			t.Fatalf("%s %s: %q, %v", c.platform, c.a.URL, shell, err)
		}
		if strings.Contains(body, "{{") {
			t.Errorf("the body holds {{, which TRMM reads as a variable:\n%s", body)
		}
		for _, h := range c.has {
			if !strings.Contains(body, h) {
				t.Errorf("%s body lacks %q:\n%s", c.platform, h, body)
			}
		}
		if sum := BodySHA256(body); len(sum) != 64 || strings.Trim(sum, "0123456789abcdef") != "" {
			t.Errorf("the SHA-256 %q", sum)
		}
		// Fixed per release and platform: the same input, the same body.
		_, again, _ := InstallerBody(c.platform, c.a, testToken)
		if again != body {
			t.Error("the body is not fixed")
		}
	}
	for _, c := range []struct {
		platform, token string
		a               Address
	}{
		{PlatformWindows, "not-a-token", plain},
		{PlatformWindows, testToken + "'; rm -rf /", plain},
		{PlatformWindows, testToken, Address{URL: "https://rmm.example.net/'; calc"}},
		{PlatformWindows, testToken, Address{URL: "ftp://rmm.example.net"}},
		{PlatformWindows, testToken, Address{URL: "https://rmm.example.net/{{x}}"}},
		{PlatformWindows, testToken, Address{URL: "https://rmm.example.net", KeyPin: "abc"}},
		{PlatformLinux, testToken, Address{URL: "https://rmm.example.net", CurlPin: "sha256//'x'"}},
		{"darwin", testToken, plain},
	} {
		if _, _, err := InstallerBody(c.platform, c.a, c.token); err == nil {
			t.Errorf("%s %q %+v: written", c.platform, c.token, c.a)
		}
	}
}

func TestParseEnrolled(t *testing.T) {
	id := uuid.New()
	out := "easyrmm: downloading easyrmm-agent.exe from https://rmm.example.net\nEnrolled with https://rmm.example.net as device " + id.String() + ".\neasyrmm: done.\n"
	e, ok := ParseEnrolled(out)
	if !ok || e.Device != id || e.Already || e.Server != "https://rmm.example.net" {
		t.Errorf("enrolled %+v %v", e, ok)
	}
	other := uuid.New()
	e, ok = ParseEnrolled(out + "Already enrolled with https://rmm.example.net as device " + other.String() + ".\n")
	if !ok || e.Device != other || !e.Already {
		t.Errorf("already %+v %v", e, ok)
	}
	for _, s := range []string{"", "easyrmm: the agent was not installed (exit code 1)", "Enrolled with x as device not-a-uuid."} {
		if _, ok := ParseEnrolled(s); ok {
			t.Errorf("%q parsed", s)
		}
	}
}

func TestCutAndRedact(t *testing.T) {
	short := "ok\n"
	if cutOutput(short, MaxOutput) != short {
		t.Error("a short answer was cut")
	}
	long := strings.Repeat("é", 3000) + "the end"
	got := cutOutput(long, MaxOutput)
	if len(got) > MaxOutput || !strings.HasSuffix(got, "the end") || !strings.HasPrefix(got, "[…]\n") || !utf8.ValidString(got) {
		t.Errorf("cut to %d bytes, valid %v", len(got), utf8.ValidString(got))
	}
	if r := redact("key "+fakeKey+" token "+testToken, fakeKey, testToken, "short"); strings.Contains(r, fakeKey) || strings.Contains(r, testToken) ||
		strings.Count(r, "[redacted]") != 2 {
		t.Errorf("redacted %q", r)
	}
	if answerText(&ScriptAnswer{Word: "timeout"}) != "timeout" {
		t.Error("word")
	}
	if got := answerText(&ScriptAnswer{Stdout: "out", Stderr: "err"}); got != "out\n--- stderr ---\nerr" {
		t.Errorf("text %q", got)
	}
}

func TestCleanText(t *testing.T) {
	if got := cleanText("  Main\tOffice\x00\n ", 200); got != "Main Office" {
		t.Errorf("%q", got)
	}
	if got := cleanText(strings.Repeat("é", 300), 200); utf8.RuneCountInString(got) != 200 {
		t.Errorf("%d runes", utf8.RuneCountInString(got))
	}
	if got := cleanText("bad \xff utf8", 200); got != "bad utf8" {
		t.Errorf("%q", got)
	}
}

func TestConfirmationSentence(t *testing.T) {
	a, b := uuid.New(), uuid.New()
	sel := []selected{{site: a, siteName: "Main Office", orgName: "Contoso"}}
	if got := confirmation(sel).Sentence; got != "Install EasyRMM's agent on 1 computer in Main Office through TacticalRMM. Their TRMM agent stays." {
		t.Errorf("%q", got)
	}
	for i := 0; i < 11; i++ {
		sel = append(sel, selected{site: a, siteName: "Main Office", orgName: "Contoso"})
	}
	if got := confirmation(sel).Sentence; got != "Install EasyRMM's agent on 12 computers in Main Office through TacticalRMM. Their TRMM agent stays." {
		t.Errorf("%q", got)
	}
	c := uuid.New()
	sel = append(sel, selected{site: b, siteName: "Main Office", orgName: "Fabrikam"}, selected{site: c, siteName: "Warehouse", orgName: "Contoso"})
	conf := confirmation(sel)
	if conf.Sentence != "Install EasyRMM's agent on 14 computers in Main Office (Contoso), Main Office (Fabrikam) and Warehouse through TacticalRMM. Their TRMM agent stays." ||
		len(conf.Sites) != 3 || conf.Computers != 14 {
		t.Errorf("%+v", conf)
	}
}
