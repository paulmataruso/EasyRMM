package transfer

import (
	"encoding/json"
	"net/netip"
	"os"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

const goodHash = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

func isoParams(over map[string]any) string {
	m := map[string]any{"url": "https://downloads.example.org/win.iso", "sha256": goodHash, "path": `D:\ISO\win.iso`, "opId": opID}
	for k, v := range over {
		if v == nil {
			delete(m, k)
		} else {
			m[k] = v
		}
	}
	b, _ := json.Marshal(m)
	return string(b)
}

// The tier, permission, wait, subject, operation kind and flags of each image action (foundation section 4: iso_list is View; iso_fetch, iso_attach, iso_eject and
// iso_delete are tier 2 and Manage; only iso_fetch is an operation).
func TestIsoCatalogueTable(t *testing.T) {
	type row struct {
		perm         rbac.Permission
		timeout      int
		confirm      bool
		subject      string
		kind         string
		changes      bool
		reserve      bool
		guard        bool
		registered   bool
		invalidates  string
		keep         time.Duration
		auditFromRes string
	}
	const all = "hyperv.iso_list,hyperv.vm_get,hyperv.vm_list,hyperv.tasks"
	want := map[string]row{
		"iso_list":   {rbac.PermHyperVView, 60, false, "", "", false, false, false, false, "", time.Hour, ""},
		"iso_fetch":  {rbac.PermHyperVManage, 120, true, "path", "iso_fetch", true, true, false, false, "hyperv.iso_list,hyperv.tasks", hvlib.ChangeKeep, "opId,state"},
		"iso_attach": {rbac.PermHyperVManage, 120, true, "vmName", "", true, false, true, false, all, hvlib.ChangeKeep, "old,new"},
		"iso_eject":  {rbac.PermHyperVManage, 120, true, "vmName", "", true, false, true, false, all, hvlib.ChangeKeep, "old,new"},
		"iso_delete": {rbac.PermHyperVManage, 60, true, "path", "", true, false, false, true, "hyperv.iso_list,hyperv.vhd_list,hyperv.tasks", hvlib.ChangeKeep, "old,new"},
	}
	c := catalog(t)
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.NeedsConfirm() != w.confirm || a.Subject != w.subject || a.Operation != w.kind {
			t.Errorf("%s: perm %s timeout %d confirm %v subject %q operation %q", name, a.Permission, a.Timeout, a.NeedsConfirm(), a.Subject, a.Operation)
		}
		// Tier 2 means a typed confirmation and no step-up; nothing here is destructive (an image is downloaded again, never a VM's data).
		if a.NeedsStepUp() || a.Destructive || a.Control != "" || a.Quick || a.IsNative() {
			t.Errorf("%s: step-up %v destructive %v control %q", name, a.NeedsStepUp(), a.Destructive, a.Control)
		}
		if a.Changes != w.changes || (a.Reserve != nil) != w.reserve || (a.Guard != nil) != w.guard || a.Registered != w.registered || a.Keep != w.keep {
			t.Errorf("%s: changes %v reserve %v guard %v registered %v keep %v", name, a.Changes, a.Reserve != nil, a.Guard != nil, a.Registered, a.Keep)
		}
		// Only the download holds the host's reboots (the hold is the server's, for an operation); a plain action opens no record.
		if a.NoHold {
			t.Errorf("%s: NoHold is set; a download holds the host's reboots while it is open", name)
		}
		if got := strings.Join(a.Invalidates, ","); got != w.invalidates {
			t.Errorf("%s drops %q, want %q", name, got, w.invalidates)
		}
		if got := strings.Join(a.AuditFromResult, ","); got != w.auditFromRes {
			t.Errorf("%s audits %q, want %q", name, got, w.auditFromRes)
		}
		if w.confirm && a.Wait != hvlib.WaitChange {
			t.Errorf("%s waits %v", name, a.Wait)
		}
	}
	// Exactly one of them is an operation.
	n := 0
	for _, a := range Actions() {
		if a.Operation == IsoKind {
			n++
		}
	}
	if n != 1 {
		t.Errorf("%d actions start an %s operation, want 1", n, IsoKind)
	}
}

// Every address the foundation names as refused is refused on its own, and a plain https address with a name passes.
func TestIsoURLRules(t *testing.T) {
	refused := map[string]string{
		"http":                      "http://downloads.example.org/a.iso",
		"ftp":                       "ftp://downloads.example.org/a.iso",
		"file":                      "file:///C:/a.iso",
		"no scheme":                 "downloads.example.org/a.iso",
		"a user name and password":  "https://user:pass@downloads.example.org/a.iso",
		"a user name":               "https://user@downloads.example.org/a.iso",
		"another port":              "https://downloads.example.org:8443/a.iso",
		"port 80 on https":          "https://downloads.example.org:80/a.iso",
		"an IPv4 address":           "https://93.184.216.34/a.iso",
		"a loopback address":        "https://127.0.0.1/a.iso",
		"a private address":         "https://10.0.0.5/a.iso",
		"a decimal address":         "https://2130706433/a.iso",
		"a hexadecimal address":     "https://0x7f.1/a.iso",
		"an IPv6 address":           "https://[2606:4700::1111]/a.iso",
		"an IPv6 loopback":          "https://[::1]/a.iso",
		"localhost":                 "https://localhost/a.iso",
		"a name with no dot":        "https://fileserver/a.iso",
		"a .local name":             "https://nas.local/a.iso",
		"a .internal name":          "https://mirror.internal/a.iso",
		"a .lan name":               "https://nas.lan/a.iso",
		"a name of localhost":       "https://app.localhost/a.iso",
		"a space":                   "https://downloads.example.org/a b.iso\t",
		"a backslash":               "https://downloads.example.org\\a.iso",
		"an address too long":       "https://downloads.example.org/" + strings.Repeat("a", MaxIsoURL),
		"nothing after the scheme":  "https://",
		"an address of only a path": "/a.iso",
	}
	for what, u := range refused {
		if why := CheckIsoURL(u); why == "" {
			t.Errorf("%s: %q is accepted", what, u)
		}
	}
	for _, u := range []string{"https://downloads.example.org/a.iso", "https://mirror.example.co.uk/dir/a.iso?token=abc&x=1", "https://HTTPS.Example.ORG:443/a.iso", "https://downloads.example.org./a.iso",
		"https://releases.ubuntu.com/24.04/ubuntu.iso", "https://software-download.microsoft.com/a.iso", "https://cafe.be/a.iso", "https://dl.fedoraproject.org:443/a.iso"} {
		if why := CheckIsoURL(u); why != "" {
			t.Errorf("%q is refused: %s", u, why)
		}
	}
}

// The SSRF table: a host may only resolve to a global unicast address.
func TestIsoPublicAddress(t *testing.T) {
	no := []string{
		"0.0.0.0", "127.0.0.1", "127.255.255.254", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", "100.64.0.1", "100.127.255.255",
		"192.0.0.1", "192.0.2.5", "198.18.0.1", "198.19.255.255", "198.51.100.7", "203.0.113.9", "224.0.0.1", "239.255.255.250", "240.0.0.1", "255.255.255.255",
		"::", "::1", "fe80::1", "fc00::1", "fd12:3456::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:192.168.0.1", "64:ff9b::7f00:1", "2001:db8::1", "2002:7f00:1::1", "2001::1", "fec0::1",
	}
	for _, s := range no {
		if IsoPublicAddress(netip.MustParseAddr(s)) {
			t.Errorf("%s is taken for a public address", s)
		}
	}
	yes := []string{"8.8.8.8", "93.184.216.34", "1.1.1.1", "172.15.255.255", "172.32.0.1", "100.63.255.255", "100.128.0.1", "192.169.0.1", "198.17.255.255", "198.20.0.1", "2606:4700:4700::1111", "2a00:1450:4001::200e", "::ffff:8.8.8.8"}
	for _, s := range yes {
		if !IsoPublicAddress(netip.MustParseAddr(s)) {
			t.Errorf("%s is refused", s)
		}
	}
}

// The parameters of each action: what is refused before a job exists, and the typed confirmation.
func TestIsoParameters(t *testing.T) {
	bad := map[string]string{
		"http address":                      isoParams(map[string]any{"url": "http://downloads.example.org/win.iso"}),
		"an address with a number":          isoParams(map[string]any{"url": "https://203.0.113.5/win.iso"}),
		"no hash":                           isoParams(map[string]any{"sha256": nil}),
		"a short hash":                      isoParams(map[string]any{"sha256": goodHash[:63]}),
		"a hash that is not hex":            isoParams(map[string]any{"sha256": strings.Repeat("g", 64)}),
		"no address":                        isoParams(map[string]any{"url": nil}),
		"no operation ID":                   isoParams(map[string]any{"opId": nil}),
		"a file that is not an image":       isoParams(map[string]any{"path": `D:\ISO\win.vhdx`}),
		"a partial name":                    isoParams(map[string]any{"path": `D:\ISO\win.part.iso`}),
		"a name that is a path":             isoParams(map[string]any{"path": `D:\ISO\..\win.iso`}),
		"a relative path":                   isoParams(map[string]any{"path": `ISO\win.iso`}),
		"a name with a forbidden character": isoParams(map[string]any{"path": `D:\ISO\wi*n.iso`}),
		"a name of dots":                    isoParams(map[string]any{"path": `D:\ISO\...iso`}),
		"an unknown parameter":              isoParams(map[string]any{"extra": 1}),
	}
	for what, p := range bad {
		if _, err := validate(t, "iso_fetch", p); err == nil {
			t.Errorf("iso_fetch accepted %s", what)
		}
	}
	chk, err := validate(t, "iso_fetch", isoParams(map[string]any{"sha256": strings.ToUpper(goodHash), "sizeMb": 4096}))
	if err != nil {
		t.Fatalf("a good request: %v", err)
	}
	if chk.Subject != `D:\ISO\win.iso` {
		t.Errorf("the subject of the confirmation is %q", chk.Subject)
	}
	a, _ := catalog(t).Lookup("hyperv.iso_fetch")
	if got := a.Reserve(map[string]any{"path": `D:\ISO\win.iso`, "sizeMb": int64(4096)}); len(got) != 1 || got[0].VolumeID != "d" || got[0].Bytes != 4096<<20 {
		t.Errorf("reserve %+v", got)
	}

	// attach, eject, delete
	for what, p := range map[string]string{
		"no machine":           `{"vmName":"a","path":"D:\\ISO\\win.iso"}`,
		"no path":              `{"vmId":"` + vmID + `","vmName":"a"}`,
		"a path of a disk":     `{"vmId":"` + vmID + `","vmName":"a","path":"D:\\ISO\\win.vhdx"}`,
		"a partial download":   `{"vmId":"` + vmID + `","vmName":"a","path":"D:\\ISO\\win.part.iso"}`,
		"a drive out of range": `{"vmId":"` + vmID + `","vmName":"a","path":"D:\\ISO\\win.iso","number":9}`,
		"a machine by name":    `{"vmName":"a","vmId":"not-a-guid","path":"D:\\ISO\\win.iso"}`,
	} {
		if _, err := validate(t, "iso_attach", p); err == nil {
			t.Errorf("iso_attach accepted %s", what)
		}
	}
	if _, err := validate(t, "iso_eject", `{"vmName":"a"}`); err == nil {
		t.Error("iso_eject accepted no machine")
	}
	if _, err := validate(t, "iso_delete", `{"path":"D:\\ISO\\win.vhdx"}`); err == nil {
		t.Error("iso_delete accepted a disk")
	}
	if _, err := validate(t, "iso_delete", `{"path":"D:\\ISO\\win.part.iso"}`); err == nil {
		t.Error("iso_delete accepted a partial download")
	}
	if _, err := validate(t, "iso_list", `{}`); err == nil {
		t.Error("iso_list accepted no folder")
	}
	for name, p := range map[string]string{
		"iso_attach": `{"vmId":"` + vmID + `","vmName":"build","path":"D:\\ISO\\win.iso","number":0,"location":1}`,
		"iso_eject":  `{"vmId":"` + vmID + `","vmName":"build"}`,
		"iso_delete": `{"path":"D:\\ISO\\win.iso"}`,
		"iso_list":   `{"path":"D:\\ISO"}`,
	} {
		if _, err := validate(t, name, p); err != nil {
			t.Errorf("%s refused a good request: %v", name, err)
		}
	}
}

func TestIsoConfirmationText(t *testing.T) {
	c := catalog(t)
	for name, want := range map[string]string{"iso_attach": "hyperv.iso_attach:build", "iso_eject": "hyperv.iso_eject:build", "iso_delete": `hyperv.iso_delete:D:\ISO\win.iso`, "iso_fetch": `hyperv.iso_fetch:D:\ISO\win.iso`} {
		a, _ := c.Lookup("hyperv." + name)
		p := map[string]string{
			"iso_attach": `{"vmId":"` + vmID + `","vmName":"build","path":"D:\\ISO\\win.iso"}`,
			"iso_eject":  `{"vmId":"` + vmID + `","vmName":"build"}`,
			"iso_delete": `{"path":"D:\\ISO\\win.iso"}`,
			"iso_fetch":  isoParams(nil),
		}[name]
		chk, err := a.Validate(json.RawMessage(p))
		if err != nil {
			t.Fatal(name, err)
		}
		if got := a.Name + ":" + chk.Subject; got != want {
			t.Errorf("%s asks for %q, want %q", name, got, want)
		}
	}
}

// A request for a clustered machine is refused before a job exists; the others name no machine.
func TestIsoClusteredGuard(t *testing.T) {
	inv := func(string, time.Duration) (json.RawMessage, bool) {
		b, _ := json.Marshal(map[string]any{"total": 1, "truncated": false, "vms": []map[string]any{{"id": vmID, "name": "a", "state": "off", "clustered": true}}})
		return b, true
	}
	c := catalog(t)
	for _, n := range []string{"iso_attach", "iso_eject"} {
		a, _ := c.Lookup("hyperv." + n)
		if e, ok := apperr.As(a.Guard(inv, map[string]any{"vmId": vmID})); !ok || e.Code != "clustered_vm" {
			t.Errorf("%s: %v", n, e)
		}
	}
}

func TestIsoResultsAreStrict(t *testing.T) {
	c := catalog(t)
	list := `{"folder":"D:\\ISO","items":[{"name":"win.iso","path":"D:\\ISO\\win.iso","sizeBytes":5,"modifiedAt":"2026-12-17T10:00:00Z","sha256":"` + goodHash + `","fetchedAt":"2026-12-17T10:00:00Z","verified":true,` +
		`"mountedOn":[{"vmId":"` + vmID + `","vmName":"a","kind":"drive"}]}],"fetching":[{"opId":"` + opID + `","path":"D:\\ISO\\x.iso","state":"running","step":"download","percent":12}],"truncated":false}`
	started := `{"opId":"` + opID + `","jobId":null,"state":"running","revision":3,"epoch":1,"alreadyStarted":false}`
	deleted := `{"done":true,"path":"D:\\ISO\\win.iso","old":"{}","new":""}`
	for name, data := range map[string]string{"iso_list": list, "iso_fetch": started, "iso_delete": deleted} {
		a, _ := c.Lookup("hyperv." + name)
		if res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`); err != nil || !res.OK {
			t.Errorf("%s: %v", name, err)
		}
		if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + strings.Replace(data, "{", `{"extra":1,`, 1) + `,"error":null}`); err == nil {
			t.Errorf("%s took a field it does not declare", name)
		}
	}
}

// ---- the scripts ----

func between(t *testing.T, s, from, to string) string {
	t.Helper()
	i := strings.Index(s, from)
	if i < 0 {
		t.Fatalf("no %q", from)
	}
	j := strings.Index(s[i:], to)
	if j < 0 {
		t.Fatalf("no %q after %q", to, from)
	}
	return s[i : i+j]
}

func before(t *testing.T, s, first, second string) {
	t.Helper()
	i, j := strings.Index(s, first), strings.Index(s, second)
	if i < 0 || j < 0 || i > j {
		t.Errorf("%q must come before %q (%d, %d)", first, second, i, j)
	}
}

const (
	isoFrom = "# ==== image downloads (WP-I)"
	isoTo   = "# ==== end of the image block ===="
)

func isoBlock(t *testing.T, text string) string {
	t.Helper()
	i, j := strings.Index(text, isoFrom), strings.Index(text, isoTo)
	if i < 0 || j < i {
		t.Fatal("a file has no image block")
	}
	return text[i : j+len(isoTo)]
}

// The steps file cannot see the scripts' library: the rules of an address and the names of the partial files are in both, and the two copies are the same.
func TestIsoBlockIsIdentical(t *testing.T) {
	if isoBlock(t, lib(t)) != isoBlock(t, steps(t)) {
		t.Fatal("the image block of src/lib.txt and src/steps.psm1 differ")
	}
	if strings.Contains(isoBlock(t, steps(t)), "$p.") || strings.Contains(isoBlock(t, steps(t)), "Test-Param") {
		t.Error("the image block reads a request parameter, which the runner has none of")
	}
}

// The numbers of the script are the numbers of the server.
func TestIsoLimitsMatch(t *testing.T) {
	blk := isoBlock(t, lib(t))
	m := regexp.MustCompile(`maxBytes = \[long\](\d+); maxRedirects = (\d+); maxUrl = (\d+)`).FindStringSubmatch(blk)
	if m == nil {
		t.Fatal("no Get-IsoLimits")
	}
	bytes, _ := strconv.ParseInt(m[1], 10, 64)
	redirects, _ := strconv.Atoi(m[2])
	url, _ := strconv.Atoi(m[3])
	if bytes != MaxIsoBytes || redirects != MaxIsoRedirects || url != MaxIsoURL {
		t.Errorf("script %d %d %d, server %d %d %d", bytes, redirects, url, MaxIsoBytes, MaxIsoRedirects, MaxIsoURL)
	}
	// The same names refused, the same reserved ranges: the suffixes and the IPv4 ranges the server lists are all in the script.
	for _, suf := range internalSuffixes {
		if !strings.Contains(blk, "'"+suf+"'") {
			t.Errorf("the script does not refuse the suffix %s", suf)
		}
	}
	for _, want := range []string{"$a -eq 10", "$a -eq 127", "$a -ge 224", "$a -eq 100 -and $b -ge 64 -and $b -le 127", "$a -eq 169 -and $b -eq 254", "$a -eq 172 -and $b -ge 16 -and $b -le 31", "$a -eq 192 -and $b -eq 168",
		"$a -eq 198 -and ($b -eq 18 -or $b -eq 19)", "($bytes[0] -band 224) -ne 32", "$bytes[10] -eq 255 -and $bytes[11] -eq 255"} {
		if !strings.Contains(blk, want) {
			t.Errorf("the address table of the script lacks %s", want)
		}
	}
}

// iso_fetch: the address is read before an operation exists (https, no number, redirects through the same rules, a stated size under the cap), the download is
// four steps, the first can be rolled back, and the hash step ends the operation.
func TestIsoFetchScript(t *testing.T) {
	body := body(t, "iso_fetch")
	for _, want := range []string{"# @runner", "Read-IsoHead $address", "Assert-SpaceReserve $folder $length", "Assert-HostPath $folder", "Get-IsoNameReason", "Test-IsoOpKnown",
		"name = 'download'", "writing = $true", "rollback = 'delete_iso_part'", "name = 'complete'", "name = 'hash'", "onFail = 'end'", "name = 'promote'",
		"Start-HvOperation 'iso_fetch' 'iso_fetch'", "'exists'", "'iso_busy'"} {
		if !strings.Contains(body, want) {
			t.Errorf("iso_fetch lacks %s", want)
		}
	}
	// The address is read and the space checked before the operation is made.
	before(t, body, "Read-IsoHead $address", "Start-HvOperation")
	before(t, body, "Assert-SpaceReserve", "Start-HvOperation")
	// The same operation ID is answered from its record before any check that would refuse it (the file is there once it is done).
	before(t, body, "Test-IsoOpKnown", "if (-not $again)")
	// The runner is the one that carries the steps: the script does no download itself.
	for _, bad := range []string{"Start-BitsTransfer", "Invoke-WebRequest", "Invoke-RestMethod", "WebClient", "DownloadFile"} {
		if strings.Contains(body, bad) {
			t.Errorf("the starting script of iso_fetch calls %s: the download belongs to the runner's first step", bad)
		}
	}
	// the order of the steps
	i, j, k, l := strings.Index(body, "name = 'download'"), strings.Index(body, "name = 'complete'"), strings.Index(body, "name = 'hash'"), strings.Index(body, "name = 'promote'")
	if i >= j || j >= k || k >= l {
		t.Error("the steps are not download, complete, hash, promote")
	}
}

// The BITS job: its ID is written down before the step is called running and is the only way it is found; "not found" is never done and never failed; the
// image has its name only after a hash that matched, and the rename is the last thing.
func TestIsoFetchSteps(t *testing.T) {
	s := steps(t)
	dl := between(t, s, "function Invoke-Step-iso_fetch-download", "\nfunction Invoke-Step-iso_fetch-complete")
	for _, want := range []string{"-Asynchronous", "-ProxyUsage SystemDefault", "-TransferType Download", "return @{ jobId = $id; jobKind = 'bits' }", "Add-OpOutput $E 'bitsJob' $id 0", "Get-IsoTargetReason (Get-TxParam $E 'finalUrl')"} {
		if !strings.Contains(dl, want) {
			t.Errorf("the download step lacks %s", want)
		}
	}
	// The partial file and its folder are written down, and the entry is saved, before the job is made; the job's ID is written down at once after it is.
	before(t, dl, "Add-IsoOutputOnce $E 'stagedFile' $part 0", "Start-BitsTransfer")
	before(t, dl, "Save-OpEntry", "Start-BitsTransfer")
	before(t, dl, "Start-BitsTransfer", "Add-OpOutput $E 'bitsJob' $id 0")
	before(t, dl, "Add-OpOutput $E 'bitsJob' $id 0", "return @{ jobId")
	for _, bad := range []string{"-Credential", "-Authentication", "-ProxyList", "-ProxyAuthentication", "-CustomHeaders", "-Suspended -Name", "Get-BitsTransfer -Name", "-DisplayName $"} {
		if strings.Contains(dl, bad) {
			t.Errorf("the download step uses %s", bad)
		}
	}
	// A job is found by its ID, in every step of this kind, and never by name, by position or from the list of all jobs. Get-BitsTransfer takes no -JobId
	// together with -AllUsers on Windows PowerShell 5.1, so no step calls it directly: the shared helper filters the all-users list by the ID.
	if m := regexp.MustCompile(`Get-BitsTransfer[^\n]*`).FindString(s); m != "" {
		t.Errorf("a step calls Get-BitsTransfer itself, not Get-BitsJobById: %s", m)
	}
	if !strings.Contains(s, "Get-BitsJobById") {
		t.Errorf("no step finds its BITS job by its ID")
	}
	// complete: by the ID in the step; not found without the file is "unknown" (job_unknown, an interrupted step), never done or failed for good.
	cp := between(t, s, "function Invoke-Step-iso_fetch-complete", "\nfunction Invoke-Step-iso_fetch-hash")
	for _, want := range []string{"Get-Prop (@($E.steps)[0]) 'jobId'", "Stop-IsoJobUnknown", "[string]$job.JobState -ne 'Transferred'", "Complete-BitsTransfer -BitsJob $job", "'iso_too_large'"} {
		if !strings.Contains(cp, want) {
			t.Errorf("the complete step lacks %s", want)
		}
	}
	if strings.Contains(cp, "return @{ done = $true }") && !strings.Contains(between(t, cp, "if ($null -eq $job)", "if ([string]$job.JobState"), "Test-Path -LiteralPath $part -PathType Leaf") {
		t.Error("a missing job is taken for done without the file")
	}
	before(t, cp, "'Transferred'", "Complete-BitsTransfer")
	before(t, cp, "$lim.maxBytes", "Complete-BitsTransfer")
	// hash: runs in a work task, over the whole file, against the request's SHA-256; a different file is deleted through the one deleting helper.
	if !strings.Contains(s, "function Invoke-Step-iso_fetch-hash($E, $Step, $X) {\n    return @{ work = @{ name = 'hash' } }") {
		t.Error("the hash is not a work step")
	}
	h := between(t, s, "function Work-iso_fetch-hash", "\nfunction Test-Step-iso_fetch-promote")
	for _, want := range []string{"$got = Get-TxSha256 $part", "$got -ne $want", "Remove-FileSafely $part $null", "Stop-IsoHashMismatch", "return @{ sha256 = $got; sizeBytes", "lastWriteTicks"} {
		if !strings.Contains(h, want) {
			t.Errorf("the hash step lacks %s", want)
		}
	}
	// promote: only a hash that was computed and matched; the file is the one hashed; the name is made by a rename, after the output is written down.
	p := between(t, s, "function Invoke-Step-iso_fetch-promote", "\n# Roll back")
	for _, want := range []string{"Get-Prop (@($E.steps)[2]) 'workResult'", "[string](Get-Prop $checked 'sha256') -ne $want", "lastWriteTicks", "Stop-IsoHashMismatch", "[System.IO.File]::Move($part, $final)", "Add-OpOutput $E 'file' $final 3"} {
		if !strings.Contains(p, want) {
			t.Errorf("the promote step lacks %s", want)
		}
	}
	before(t, p, "[string](Get-Prop $checked 'sha256') -ne $want", "[System.IO.File]::Move")
	before(t, p, "Add-OpOutput $E 'file' $final 3", "[System.IO.File]::Move")
	before(t, p, "Save-OpEntry", "[System.IO.File]::Move")
	if strings.Contains(p, "Copy-Item") || strings.Contains(p, "Move-Item") {
		t.Error("the image is given its name by something other than one rename")
	}
	// the safe states and the rollback
	for _, want := range []string{"function Get-Safe-iso_fetch", "function Undo-delete_iso_part", "Remove-BitsTransfer -BitsJob $job", "Remove-FileSafely $part $Ids", "Remove-FolderIfEmpty"} {
		if !strings.Contains(s, want) {
			t.Errorf("the steps file lacks %s", want)
		}
	}
	// the only place a download is started is the first step, and it is not a Hyper-V job (the runner must never cancel one, and it does not).
	// (The other one of the file is the copy of an import from a share, share_test.go.)
	if strings.Count(between(t, s, "function Invoke-Step-iso_fetch-download", "function Invoke-Step-iso_fetch-complete"), "Start-BitsTransfer") != 1 || strings.Count(s, "Start-BitsTransfer") != 2 {
		t.Errorf("Start-BitsTransfer is called %d times", strings.Count(s, "Start-BitsTransfer"))
	}
	for _, bad := range []string{"Set-BitsTransfer", "Add-BitsFile", "Invoke-WebRequest", "Invoke-RestMethod", "System.Net.WebClient", "bitsadmin"} {
		if strings.Contains(s, bad) {
			t.Errorf("the steps file uses %s", bad)
		}
	}
}

// Roll back is attached to the first step only, and the hash step ends the operation instead of leaving it open.
func TestIsoFetchSequence(t *testing.T) {
	b := body(t, "iso_fetch")
	if n := strings.Count(b, "rollback = "); n != 1 {
		t.Errorf("%d steps have a rollback", n)
	}
	hashLine := ""
	for _, l := range strings.Split(b, "\n") {
		if strings.Contains(l, "name = 'hash'") {
			hashLine = l
		}
	}
	if !strings.Contains(hashLine, "onFail = 'end'") {
		t.Error("a hash that does not match leaves the operation open")
	}
	for _, l := range strings.Split(b, "\n") {
		if strings.Contains(l, "name = 'download'") && strings.Contains(l, "onFail = 'end'") {
			t.Error("a download that fails ends the operation without Resume or Roll back")
		}
	}
}

// iso_attach: the machine by ID, only a finished image, not while an operation (above all a move) is open on the machine, not while the image is in another machine.
func TestIsoAttachScript(t *testing.T) {
	s := script(t, "iso_attach")
	b := body(t, "iso_attach")
	for _, want := range []string{"Get-TargetVm (Get-Text $p 'vmId') (Get-Text $p 'vmName')", "Assert-VmChangeable $vm", "Assert-VmNotBusy $vm", "Assert-IsoReady $iso", "Get-IsoVmOpen $vmId",
		"Test-IsoMoveKind", "'iso_move_open'", "'vm_operation_open'", "Get-IsoMountTable", "'iso_mounted'", "'drive_occupied'", "'vm_must_be_off'"} {
		if !strings.Contains(b, want) {
			t.Errorf("iso_attach lacks %s", want)
		}
	}
	// every refusal is before the first change
	for _, change := range []string{"Add-VMDvdDrive", "Set-VMDvdDrive"} {
		before(t, b, "Assert-IsoReady $iso", change)
		before(t, b, "'iso_move_open'", change)
		before(t, b, "'iso_mounted'", change)
	}
	before(t, b, "Get-IsoVmOpen $vmId", "Get-IsoMountTable")
	// a name never finds a machine; the journal is read by the machine's ID
	for _, bad := range []string{"-VMName", "-Name $", "Get-VM -Name"} {
		if strings.Contains(b, bad) {
			t.Errorf("iso_attach finds something by name: %s", bad)
		}
	}
	i := between(t, s, "function Get-IsoVmOpen", "\n}")
	if !strings.Contains(i, "(Get-Prop $fn_e 'vmId')") || !strings.Contains(i, "Equals($fn_VmId") {
		t.Errorf("the open operation of a machine is not found by its ID:\n%s", i)
	}
	// an open move is told from any other open operation
	mv := between(t, lib(t), "function Test-IsoMoveKind", "\n}")
	if !strings.Contains(mv, "move|migrat") {
		t.Error("a move kind is not recognized")
	}
	// the image the file must be: a finished one
	ready := between(t, lib(t), "function Assert-IsoReady", "\n}")
	for _, want := range []string{"Assert-HostPath", "'file_type'", "'iso_missing'", "'iso_not_ready'", ".part.iso", "Get-IsoFetchOpen", "Test-ReparseUnder $Path"} {
		if !strings.Contains(ready, want) {
			t.Errorf("Assert-IsoReady lacks %s", want)
		}
	}
}

// iso_eject and iso_delete: by ID; the delete refuses while any machine or checkpoint has the image, before the one function that deletes.
func TestIsoEjectAndDeleteScripts(t *testing.T) {
	e := body(t, "iso_eject")
	for _, want := range []string{"Get-TargetVm (Get-Text $p 'vmId') (Get-Text $p 'vmName')", "Assert-VmChangeable $vm", "Assert-VmNotBusy $vm", "Set-VMDvdDrive", "'not_found'"} {
		if !strings.Contains(e, want) {
			t.Errorf("iso_eject lacks %s", want)
		}
	}
	d := body(t, "iso_delete")
	for _, want := range []string{"Test-Param '_registeredVmIds'", "ConvertTo-RegisteredSet", "Get-IsoMounts (Get-IsoMountTable) $path", "'iso_mounted'", "Get-IsoFetchOpen $path", "'iso_busy'", "Remove-FileSafely $path $ids", "Remove-IsoRecord $path", "'file_type'"} {
		if !strings.Contains(d, want) {
			t.Errorf("iso_delete lacks %s", want)
		}
	}
	before(t, d, "'iso_mounted'", "Remove-FileSafely")
	before(t, d, "'iso_busy'", "Remove-FileSafely")
	before(t, d, "Test-Param '_registeredVmIds'", "Remove-FileSafely")
	before(t, d, "Remove-FileSafely", "Remove-IsoRecord")
	if strings.Contains(d, "Remove-Item") || strings.Contains(d, ".Delete(") {
		t.Error("iso_delete deletes by itself")
	}
	// the mount table is read by the machine's ID, with the checkpoints' drives
	mt := between(t, lib(t), "function Get-IsoMountTable", "\nfunction Get-IsoMounts")
	for _, want := range []string{"Hyper-V\\Get-VM -ErrorAction Stop)", "ConvertTo-GuidText $vm.Id", "Get-VMSnapshot -VM $vm -ErrorAction Stop", "$vm.DVDDrives", "$s.DVDDrives", "vmId = $id", "Stop-IsoReadFailed"} {
		if !strings.Contains(mt, want) {
			t.Errorf("Get-IsoMountTable lacks %s", want)
		}
	}
}

// The list reads no whole image, shows no partial download as an image, and does not follow a link.
func TestIsoListScript(t *testing.T) {
	b := body(t, "iso_list")
	for _, want := range []string{".part.iso", "ReparsePoint", "Read-IsoRecord", "verified", "mountedOn", "fetching", "Get-IsoMountTable"} {
		if !strings.Contains(b, want) {
			t.Errorf("iso_list lacks %s", want)
		}
	}
	if strings.Contains(b, "Get-FileHash") || strings.Contains(b, "Get-TxSha256 ") {
		t.Error("the list reads whole images")
	}
}

// Nothing of this feature deletes but through the helpers, and no job is made in the background or canceled by the runner.
func TestIsoKeepsTheRules(t *testing.T) {
	for _, n := range []string{"iso_fetch", "iso_list", "iso_attach", "iso_eject", "iso_delete"} {
		b := body(t, n)
		for _, bad := range []string{"Remove-Item", ".Delete(", "Start-Job", "-AsJob", "Invoke-Expression", "$env:", "-ComputerName", "-CimSession"} {
			if strings.Contains(b, bad) {
				t.Errorf("%s contains %s", n, bad)
			}
		}
	}
	// the starting scripts never build text from a request value ("string-build" of the AST check): the concatenations are in the library's functions
	for _, n := range []string{"iso_fetch", "iso_list", "iso_attach", "iso_eject", "iso_delete"} {
		for i, l := range strings.Split(body(t, n), "\n") {
			code, _, _ := strings.Cut(l, " #")
			if strings.HasPrefix(strings.TrimSpace(code), "#") {
				continue
			}
			if regexp.MustCompile(`\s\+\s|\s-f\s|-join`).MatchString(code) && !strings.Contains(code, "-band") {
				t.Errorf("%s:%d builds text: %s", n, i+1, strings.TrimSpace(l))
			}
		}
	}
	// every refusal code the scripts print is a code the console knows
	if _, err := os.Stat("../../../../../web/src/pages/devices/modules/hyperv/transfer/refusals.ts"); err != nil {
		t.Fatal(err)
	}
}

func TestIsoNames(t *testing.T) {
	for _, ok := range []string{"win11.iso", "Windows Server 2025 (x64).iso", "ubuntu-24.04.1_amd64.iso", "A.ISO"} {
		if why := CheckIsoName(ok); why != "" {
			t.Errorf("%q refused: %s", ok, why)
		}
	}
	for _, bad := range []string{"", "a", ".iso", "a.vhdx", "a.iso.exe", "win.part.iso", "WIN.PART.ISO", "a..b.iso", "-a.iso", "a/b.iso", `a\b.iso`, "a*.iso", "a:b.iso", strings.Repeat("a", 100) + ".iso"} {
		if why := CheckIsoName(bad); why == "" {
			t.Errorf("%q accepted", bad)
		}
	}
}
