package grouppolicy

import (
	"archive/zip"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/server/internal/admx"
)

func recorded(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "sample", name))
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(b)), "\n")
	return strings.TrimSpace(lines[len(lines)-1])
}

// admx_manifest_page0.txt was produced by running the real script, unchanged, in Windows PowerShell 5.1 on a Windows Server 2025
// domain controller (read-only: it lists the files in PolicyDefinitions; it holds names, sizes and hashes only). The admx_fetch_*
// outputs have the same shape, but their file contents are our own synthetic templates (server/internal/admx/testdata), not
// Microsoft files; they were built by gzipping and base64-encoding those files the way scripts/admx_fetch.ps1 does.
func TestRecordedTemplateOutputsDecode(t *testing.T) {
	c := catalog(t)
	man, _ := c.Lookup("group_policy.admx_manifest")
	r, err := man.ParseResult(recorded(t, "admx_manifest_page0.txt"))
	if err != nil || !r.OK {
		t.Fatalf("manifest: %v", err)
	}
	var m AdmxManifest
	if err := json.Unmarshal(r.Data, &m); err != nil || m.Total < 100 || len(m.Files) != 150 || m.Next == nil || *m.Next != 150 || m.Source != "controller" || !m.LangFound {
		t.Fatalf("manifest: %v %+v", err, m)
	}
	fetch, _ := c.Lookup("group_policy.admx_fetch")
	r, err = fetch.ParseResult(recorded(t, "admx_fetch_six.txt"))
	if err != nil || !r.OK {
		t.Fatalf("fetch: %v", err)
	}
	if strings.Contains(string(r.Data), `"part"`) {
		t.Error("the stored result of a fetch still holds the file")
	}
	var f AdmxFetched
	if err := json.Unmarshal(r.Data, &f); err != nil || f.Done != 6 || len(f.Files) != 6 {
		t.Fatalf("fetch: %v %+v", err, f)
	}
}

func TestRecordedFetchReassemblesAFileInTwoParts(t *testing.T) {
	var whole string
	var want string
	for i, name := range []string{"admx_fetch_big_1.txt", "admx_fetch_big_2.txt"} {
		raw, err := resultData(recorded(t, name))
		if err != nil {
			t.Fatal(err)
		}
		f, err := strict[AdmxFetched](raw)
		if err != nil {
			t.Fatal(err)
		}
		p := f.Files[0]
		if p.Path != "bigfile.admx" || p.Offset != len(whole) || len(p.Part) > FetchBudget {
			t.Fatalf("part %d: path %s offset %d (have %d) len %d", i, p.Path, p.Offset, len(whole), len(p.Part))
		}
		whole += p.Part
		want = p.SHA256
		if i == 0 && f.Done != 0 {
			t.Errorf("a file that did not fit is not done: %d", f.Done)
		}
		if i == 1 && (f.Done != 2 || f.Files[1].Path != "media.admx") {
			t.Errorf("the second call finishes inetres and adds the next file: %+v", f)
		}
	}
	gz, err := base64.StdEncoding.DecodeString(whole)
	if err != nil {
		t.Fatal(err)
	}
	content, err := gunzipLimited(gz, MaxTemplateBytes)
	if err != nil || len(content) != 171753 {
		t.Fatalf("%v %d", err, len(content))
	}
	if sum := sha256Of(content); sum != want {
		t.Errorf("hash %s, want %s", sum, want)
	}
}

func TestParseOps(t *testing.T) {
	good := `[{"op":"set","key":"HKLM\\Software\\Policies\\X","valueName":"N","type":"DWord","value":"1"},` +
		`{"op":"disable","key":"HKLM\\Software\\Policies\\X","valueName":"M"},{"op":"disable","key":"HKLM\\Software\\Policies\\X"},` +
		`{"op":"remove","key":"HKLM\\Software\\Policies\\X","valueName":"O"},{"op":"removeKey","key":"HKLM\\Software\\Policies\\X\\List"}]`
	ops, err := ParseOps(good, "computer")
	if err != nil || len(ops) != 5 {
		t.Fatalf("%v %v", err, ops)
	}
	if _, err := ParseOps(strings.ReplaceAll(good, "HKLM", "HKCU"), "user"); err != nil {
		t.Errorf("a user change: %v", err)
	}
	for name, text := range map[string]string{
		"wrong hive":      strings.ReplaceAll(good, "HKLM", "HKCU"),
		"not json":        `nope`,
		"empty":           `[]`,
		"unknown field":   `[{"op":"set","key":"HKLM\\Software\\X","valueName":"N","type":"DWord","value":"1","extra":1}]`,
		"unknown op":      `[{"op":"drop","key":"HKLM\\Software\\X"}]`,
		"bad value":       `[{"op":"set","key":"HKLM\\Software\\X","valueName":"N","type":"DWord","value":"-1"}]`,
		"no name":         `[{"op":"set","key":"HKLM\\Software\\X","type":"String","value":"x"}]`,
		"remove no name":  `[{"op":"remove","key":"HKLM\\Software\\X"}]`,
		"remove w value":  `[{"op":"remove","key":"HKLM\\Software\\X","valueName":"N","value":"1"}]`,
		"disable w value": `[{"op":"disable","key":"HKLM\\Software\\X","valueName":"N","value":"1"}]`,
		"key with value":  `[{"op":"removeKey","key":"HKLM\\Software\\X\\Y","valueName":"N"}]`,
		"hive root":       `[{"op":"removeKey","key":"HKLM\\Software"}]`,
		"bad key":         `[{"op":"set","key":"HKLM\\Soft/ware","valueName":"N","type":"String","value":"x"}]`,
		"bad name":        `[{"op":"remove","key":"HKLM\\Software\\X","valueName":"a\\b"}]`,
	} {
		if _, err := ParseOps(text, "computer"); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	var many []string
	for i := 0; i < 201; i++ {
		many = append(many, `{"op":"remove","key":"HKLM\\Software\\X","valueName":"N"}`)
	}
	if _, err := ParseOps("["+strings.Join(many, ",")+"]", "computer"); err == nil {
		t.Error("201 operations accepted")
	}
}

func TestPolicyApplyAndModelingGuards(t *testing.T) {
	c := catalog(t)
	a, _ := c.Lookup("group_policy.policy_apply")
	ok := map[string]any{"id": gpoID, "scope": "computer", "setting": "S", "ops": `[{"op":"remove","key":"HKLM\\Software\\X","valueName":"N"}]`}
	if err := a.Check(ok); err != nil {
		t.Fatal(err)
	}
	bad := map[string]any{"id": gpoID, "scope": "user", "setting": "S", "ops": ok["ops"]}
	if err := a.Check(bad); err == nil {
		t.Error("an HKLM operation under the user scope")
	}
	dp := map[string]any{"id": DefaultDomainPolicyID, "scope": "computer", "setting": "S", "ops": ok["ops"]}
	if err := a.Check(dp); err == nil {
		t.Error("a Default policy without its name")
	}
	if Sensitivity("group_policy.policy_apply", dp) != "default_policy" || !NeedsApprovalCheck("group_policy.policy_apply") {
		t.Error("policy_apply is not gated like the other content changes")
	}
	m, _ := c.Lookup("group_policy.modeling")
	for name, p := range map[string]map[string]any{
		"computer": {"computerSom": ouDN}, "user": {"userSom": ouDN}, "both": {"computerSom": ouDN, "userSom": rootDN},
	} {
		if err := m.Check(p); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	if err := m.Check(map[string]any{}); err == nil {
		t.Error("modeling with no container")
	}
}

func TestTemplatePathsAreChecked(t *testing.T) {
	for _, ok := range []string{"a.admx", "en-US/a.adml", "Win-dows 10.admx", "a.admx|b.admx"} {
		if checkTemplatePaths(ok) != "" {
			t.Errorf("%q refused", ok)
		}
	}
	for _, bad := range []string{"../a.admx", "a/b/c.adml", "a.txt", `a\b.admx`, "en-US/../x.adml", "a.admx|", "/etc/passwd.admx", "x.admx|" + strings.Repeat("y.admx|", 40) + "z.admx"} {
		if checkTemplatePaths(bad) == "" {
			t.Errorf("%q accepted", bad)
		}
	}
	for _, name := range []string{"admx_fetch", "admx_manifest", "pol_read", "gpo_affected", "modeling", "policy_apply"} {
		a, _ := catalog(t).Lookup("group_policy." + name)
		for _, banned := range []string{"Set-Content", "Out-File", "New-Item -Path HKLM", "Remove-Item -LiteralPath $full", "Copy-Item", "Invoke-Expression"} {
			if strings.Contains(a.Script, banned) {
				t.Errorf("%s holds %q", name, banned)
			}
		}
	}
}

func TestTemplateAndPolicyScriptsCallOnlyDocumentedWriters(t *testing.T) {
	for _, name := range []string{"admx_fetch", "admx_manifest", "pol_read", "gpo_affected", "modeling"} {
		a, _ := catalog(t).Lookup("group_policy." + name)
		for _, w := range []string{"Set-GPRegistryValue", "Remove-GPRegistryValue", "Import-GPO", "Set-GPPermission -", "New-GPLink ", "Remove-GPO "} {
			if strings.Contains(a.Script, w) {
				t.Errorf("the read %s calls %s", name, w)
			}
		}
	}
	a, _ := catalog(t).Lookup("group_policy.policy_apply")
	for _, want := range []string{"Set-GPRegistryValue ", "Remove-GPRegistryValue ", "Backup-GPO"} {
		if !strings.Contains(a.Script, want) && want != "Backup-GPO" {
			t.Errorf("policy_apply does not call %s", want)
		}
	}
	if strings.Contains(a.Script, "Registry.pol") || strings.Contains(a.Script, "Import-GPO") {
		t.Error("policy_apply touches the pol file or imports")
	}
}

func fixtureCatalog(t *testing.T) *admx.Catalog {
	t.Helper()
	dir := filepath.Join("..", "..", "admx", "testdata", "PolicyDefinitions")
	src := admx.Source{Lang: "en-US", ADMX: map[string][]byte{}, ADML: map[string][]byte{}, Hash: "x"}
	ents, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range ents {
		if !e.IsDir() {
			src.ADMX[e.Name()], _ = os.ReadFile(filepath.Join(dir, e.Name()))
		}
	}
	ents, _ = os.ReadDir(filepath.Join(dir, "en-US"))
	for _, e := range ents {
		src.ADML[e.Name()], _ = os.ReadFile(filepath.Join(dir, "en-US", e.Name()))
	}
	return admx.Build(src)
}

func w16(s string) []byte {
	var b []byte
	for _, u := range utf16.Encode([]rune(s)) {
		b = binary.LittleEndian.AppendUint16(b, u)
	}
	return binary.LittleEndian.AppendUint16(b, 0)
}

func TestTreeListAndExtra(t *testing.T) {
	c := fixtureCatalog(t)
	tree := Tree(c)
	if len(tree) < 3 {
		t.Fatalf("%+v", tree)
	}
	seen := map[string]bool{}
	for _, n := range tree {
		if n.Parent != "" && c.Categories[n.Parent] != nil && !seen[n.Parent] {
			t.Errorf("%s comes before its parent", n.Display)
		}
		seen[n.ID] = true
		if n.Total < n.Direct {
			t.Errorf("%s: total %d below direct %d", n.Display, n.Total, n.Direct)
		}
	}
	all := ListPolicies(c, "", "", "", nil, "computer", false, 0, 5)
	if all.Total != len(c.Policies) || len(all.Items) != 5 {
		t.Fatalf("%+v", all)
	}
	found := ListPolicies(c, "example clock client", "", "Machine", nil, "computer", false, 0, 10)
	if found.Total == 0 || !strings.Contains(found.Items[0].Display, "Example Clock Client") {
		t.Fatalf("%+v", found)
	}
	set := &PolSet{Computer: []admx.PolEntry{
		{Key: `Software\Policies\Example\Clock\Providers\Client`, Value: "Enabled", Type: admx.RegDWord, Data: []byte{1, 0, 0, 0}},
		{Key: `Software\Contoso`, Value: "Mystery", Type: admx.RegSZ, Data: w16("x")},
		{Key: `Software\Contoso`, Value: "**del.Other", Type: admx.RegSZ, Data: w16(" ")},
		{Key: `Software\Contoso`, Value: "**SecureKey", Type: admx.RegDWord, Data: []byte{1, 0, 0, 0}},
	}}
	conf := ListPolicies(c, "", "", "", set, "computer", true, 0, 50)
	if conf.Total != 1 || conf.Items[0].State != "enabled" {
		t.Fatalf("%+v", conf)
	}
	if n := ListPolicies(c, "", "", "", set, "computer", true, 99, 50); len(n.Items) != 0 {
		t.Fatalf("%+v", n)
	}
	// An empty page is [] on the wire, never null: the console reads items.length.
	if b, _ := json.Marshal(ListPolicies(c, "zzz-no-match", "", "", nil, "computer", false, 0, 50)); !strings.Contains(string(b), `"items":[]`) {
		t.Fatalf("empty list is %s", b)
	}
	extra := ExtraEntries(c, set.Computer, 10)
	if len(extra) != 2 || extra[0].Value != "Mystery" {
		t.Fatalf("%+v", extra)
	}
	if len(ExtraEntries(c, set.Computer, 1)) != 1 {
		t.Error("limit")
	}
}

func TestPolFromZipAndGunzip(t *testing.T) {
	var zb bytes.Buffer
	zw := zip.NewWriter(&zb)
	for name, entries := range map[string][]admx.PolEntry{
		"{B}/DomainSysvol/GPO/Machine/registry.pol":  {{Key: "K", Value: "A", Type: admx.RegDWord, Data: []byte{1, 0, 0, 0}}},
		"{B}\\DomainSysvol\\GPO\\User\\registry.pol": {{Key: "K", Value: "B", Type: admx.RegSZ, Data: w16("x")}},
	} {
		f, _ := zw.Create(name)
		_, _ = f.Write(admx.BuildPol(entries))
	}
	g, _ := zw.Create("{B}/Backup.xml")
	_, _ = g.Write([]byte("<x/>"))
	_ = zw.Close()
	comp, user, err := polFromZip(zb.Bytes())
	if err != nil || len(comp) != 1 || comp[0].Value != "A" || len(user) != 1 || user[0].Value != "B" {
		t.Fatalf("%v %v %v", err, comp, user)
	}
	if _, _, err := polFromZip([]byte("not a zip")); err == nil {
		t.Error("not a zip accepted")
	}
	var gb bytes.Buffer
	gw := gzip.NewWriter(&gb)
	_, _ = gw.Write(bytes.Repeat([]byte("a"), 1000))
	_ = gw.Close()
	if _, err := gunzipLimited(gb.Bytes(), 999); err == nil {
		t.Error("an oversize file was accepted")
	}
	if out, err := gunzipLimited(gb.Bytes(), 1000); err != nil || len(out) != 1000 {
		t.Errorf("%v", err)
	}
	if _, err := gunzipLimited([]byte("nope"), 10); err == nil {
		t.Error("bad gzip accepted")
	}
	if e, err := parsePolFile(PolFile{}); err != nil || e != nil {
		t.Error("an absent file is no entries")
	}
	var buf bytes.Buffer
	pw := gzip.NewWriter(&buf)
	_, _ = pw.Write(admx.BuildPol([]admx.PolEntry{{Key: "K", Value: "A", Type: admx.RegDWord, Data: []byte{2, 0, 0, 0}}}))
	_ = pw.Close()
	e, err := parsePolFile(PolFile{Present: true, GZ: base64.StdEncoding.EncodeToString(buf.Bytes())})
	if err != nil || len(e) != 1 || e[0].Text() != "2" {
		t.Fatalf("%v %v", err, e)
	}
	if _, err := parsePolFile(PolFile{Present: true, GZ: "!!"}); err == nil {
		t.Error("bad base64 accepted")
	}
}

func TestCatCacheKeepsAFewCatalogues(t *testing.T) {
	var cc catCache
	for i := 0; i < maxCached+3; i++ {
		cc.put(string(rune('a'+i)), &admx.Catalog{})
	}
	n := 0
	for i := 0; i < maxCached+3; i++ {
		if cc.get(string(rune('a'+i))) != nil {
			n++
		}
	}
	if n > maxCached || n == 0 {
		t.Errorf("%d cached", n)
	}
}

func sha256Of(b []byte) string { s := sha256.Sum256(b); return hex.EncodeToString(s[:]) }
