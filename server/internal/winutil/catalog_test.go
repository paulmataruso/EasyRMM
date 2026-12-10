package winutil

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io/fs"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"testing/fstest"
)

func mustLoad(t *testing.T) *Catalog {
	t.Helper()
	c, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// The vendored files are exactly what UPSTREAM.json hashed.
func TestVendoredFilesMatchTheirHashes(t *testing.T) {
	v, err := readVendored(upstreamFS)
	if err != nil {
		t.Fatal(err)
	}
	if v.Tag == "" || !regexp.MustCompile(`^\d{2}\.\d{2}\.\d{2}$`).MatchString(v.Tag) {
		t.Errorf("tag %q", v.Tag)
	}
	for name, want := range v.Files {
		sum := sha256.Sum256(v.files[name])
		if hex.EncodeToString(sum[:]) != want {
			t.Errorf("%s differs", name)
		}
	}
	if !bytes.Contains(v.files["LICENSE"], []byte("MIT License")) {
		t.Error("the vendored LICENSE is not upstream's MIT license")
	}
}

func TestVendoredRefusesATamperedFile(t *testing.T) {
	good, _ := readVendored(upstreamFS)
	mk := func(mod func(m fstest.MapFS)) error {
		m := fstest.MapFS{}
		raw, _ := fs.ReadFile(upstreamFS, "upstream/UPSTREAM.json")
		m["upstream/UPSTREAM.json"] = &fstest.MapFile{Data: raw}
		for name, b := range good.files {
			m["upstream/"+good.Tag+"/"+name] = &fstest.MapFile{Data: b}
		}
		mod(m)
		_, err := readVendored(m)
		return err
	}
	if err := mk(func(fstest.MapFS) {}); err != nil {
		t.Fatalf("untouched: %v", err)
	}
	if err := mk(func(m fstest.MapFS) {
		m["upstream/"+good.Tag+"/tweaks.json"].Data = append(m["upstream/"+good.Tag+"/tweaks.json"].Data, ' ')
	}); err == nil {
		t.Error("an edited file was accepted")
	}
	if err := mk(func(m fstest.MapFS) { m["upstream/"+good.Tag+"/extra.json"] = &fstest.MapFile{Data: []byte("{}")} }); err == nil {
		t.Error("a file the hashes do not cover was accepted")
	}
	if err := mk(func(m fstest.MapFS) { delete(m, "upstream/"+good.Tag+"/dns.json") }); err == nil {
		t.Error("a missing file was accepted")
	}
	if err := mk(func(m fstest.MapFS) { m["upstream/UPSTREAM.json"].Data = []byte(`{"tag":"x"}`) }); err == nil {
		t.Error("an UPSTREAM.json without a commit was accepted")
	}
	if _, err := readVendored(fstest.MapFS{}); err == nil {
		t.Error("no UPSTREAM.json was accepted")
	}
}

func TestLenientJSON(t *testing.T) {
	in := "\xEF\xBB\xBF{\"a\": \"line one\n\tline two\r\n\\\"quoted\\\"\", \"b\": 1}"
	out, err := lenientJSON([]byte(in))
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(out, &m); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	if m["a"] != "line one\n\tline two\r\n\"quoted\"" {
		t.Errorf("a = %q", m["a"])
	}
	if _, err := lenientJSON([]byte(`{"a": "open`)); err == nil {
		t.Error("an unclosed string was accepted")
	}
	if _, err := lenientJSON([]byte{'{', '"', 0xff, '"', '}'}); err == nil {
		t.Error("invalid UTF-8 was accepted")
	}
	if got, _ := lenientJSON([]byte("{\"a\": \"x\x01y\"}")); !bytes.Contains(got, []byte(`\u0001`)) {
		t.Errorf("a control character was not escaped: %s", got)
	}
	if _, err := keyOrder([]byte(`[1]`)); err == nil {
		t.Error("an array has no keys")
	}
}

// Every key upstream has is either an item or listed as left out, with a reason: a new upstream entry fails here until a
// person classifies it (the weekly sync's pull request runs this test).
func TestEveryUpstreamKeyIsAccountedFor(t *testing.T) {
	c := mustLoad(t)
	v, _ := readVendored(upstreamFS)
	seen := map[string]bool{}
	for _, it := range c.Items {
		seen[it.Key] = true
	}
	for _, o := range c.Omitted {
		if o.Reason == "" {
			t.Errorf("%s is left out without a reason", o.Key)
		}
		seen[o.Key] = true
	}
	seen[RestorePointKey] = true
	for _, file := range []string{"tweaks.json", "feature.json", "appx.json"} {
		strict, _ := lenientJSON(v.files[file])
		keys, err := keyOrder(strict)
		if err != nil {
			t.Fatal(err)
		}
		for _, k := range keys {
			if !seen[k] {
				t.Errorf("%s: %s is neither an item nor left out", file, k)
			}
		}
	}
	// The omitted keys that exist upstream: a stale entry in the table is dropped, not kept.
	for key := range omittedKeys {
		if !seen[key] {
			t.Errorf("omittedKeys names %s, which upstream no longer has", key)
		}
	}
	for key := range ownFixes {
		if _, ok := c.byKey[key]; !ok {
			t.Errorf("ownFixes names %s, which is not an item", key)
		}
	}
}

func TestCatalogShape(t *testing.T) {
	c := mustLoad(t)
	tabs := map[string]int{}
	for _, it := range c.Items {
		tabs[it.Tab]++
		if it.Label == "" || it.Group == "" || it.def == nil && it.choiceDefs == nil {
			t.Errorf("%s is incomplete: %+v", it.Key, it)
		}
		if it.Kind == KindToggle && it.Tab != TabToggles {
			t.Errorf("%s: a toggle is in the %s tab", it.Key, it.Tab)
		}
		if it.Dangerous && it.Warning == "" {
			t.Errorf("%s is dangerous with no warning", it.Key)
		}
	}
	for _, tab := range []string{TabTweaks, TabToggles, TabFeatures, TabFixes, TabDebloat, TabDNS} {
		if tabs[tab] == 0 {
			t.Errorf("the %s tab is empty", tab)
		}
	}
	if tabs[TabToggles] < 20 || tabs[TabTweaks] < 30 {
		t.Errorf("tabs: %v", tabs)
	}
	if len(c.Apps) < 200 {
		t.Errorf("%d applications", len(c.Apps))
	}
	if c.Presets["Standard"] == nil || c.Presets["Minimal"] == nil {
		t.Error("the presets were not read")
	}
	if c.restorePoint == nil {
		t.Error("the restore point step was not found")
	}
	if _, ok := c.Item(RestorePointKey); ok {
		t.Error("the restore point is an option of a run, not an item")
	}
	it, _ := c.Item("WPFTweaksTelemetry")
	if it == nil || !it.Reversible || it.Group != "Essential Tweaks" || len(it.Presets) == 0 {
		t.Errorf("telemetry: %+v", it)
	}
	// 60 of upstream's 69 tweaks carry an undo (the research's count); the classification must not have lost them.
	var withUndo, tweaks int
	for _, it := range c.Items {
		if it.Tab == TabTweaks || it.Tab == TabToggles {
			tweaks++
			if it.Reversible {
				withUndo++
			}
		}
	}
	if withUndo < 50 {
		t.Errorf("%d of %d tweaks have an undo", withUndo, tweaks)
	}
}

func TestPerUserClassification(t *testing.T) {
	c := mustLoad(t)
	want := map[string]bool{
		"WPFToggleDarkMode": true, "WPFToggleTaskbarAlignment": true, "WPFTweaksRightClickMenu": true, "WPFTweaksDisplay": true,
		"WPFTweaksDisableStoreSearch": true, "WPFToggleNumLock": true, "WPFToggleLongPaths": false,
		"WPFTweaksServices": false, "WPFToggleDetailedBSoD": false, "WPFTweaksHiber": false,
	}
	for key, w := range want {
		it, ok := c.Item(key)
		if !ok {
			t.Fatalf("no item %s", key)
		}
		if it.NeedsUser != w {
			t.Errorf("%s needsUser = %v, want %v", key, it.NeedsUser, w)
		}
	}
	// The research counted 25 of the 69 tweaks as writing HKCU.
	n := 0
	for _, it := range c.Items {
		if (it.Tab == TabTweaks || it.Tab == TabToggles) && it.NeedsUser {
			n++
		}
	}
	if n < 20 {
		t.Errorf("%d tweaks need a user", n)
	}
	// A script that uses a user's folder runs once for each user.
	it, _ := c.Item("WPFTweaksDisableStoreSearch")
	if len(it.def.Invoke) != 1 || !it.def.Invoke[0].PerUser {
		t.Errorf("store search: %+v", it.def.Invoke)
	}
	it, _ = c.Item("WPFTweaksHiber")
	if it.def.Invoke[0].PerUser {
		t.Error("powercfg is not a per-user step")
	}
}

// What upstream's scripts may reach is read by a person before it is pinned: a script that fetches or runs internet code is
// refused unless this test's table names it and says why it is fine.
func TestScriptsDoNotFetchOrRunInternetCode(t *testing.T) {
	c := mustLoad(t)
	for _, it := range c.Items {
		var d []*runDef
		d = append(d, it.def)
		for _, cd := range it.choiceDefs {
			d = append(d, cd)
		}
		for _, def := range d {
			for _, s := range slices.Concat(def.Invoke, def.Undo) {
				if internetPattern.MatchString(s.Text) {
					if _, ok := reviewedInternet[it.Key]; !ok {
						t.Errorf("%s: a script reaches the network and was not reviewed: %.120q", it.Key, s.Text)
					}
					if regexp.MustCompile(`(?i)\b(invoke-webrequest|invoke-restmethod|invoke-expression|iex|irm|iwr|downloadstring|downloadfile|start-bitstransfer|webclient)\b`).MatchString(s.Text) {
						t.Errorf("%s: a script downloads or evaluates text: %.120q", it.Key, s.Text)
					}
				}
			}
		}
	}
	if !internetPattern.MatchString("irm https://x | iex") || internetPattern.MatchString("Get-Service foo") {
		t.Error("the denylist pattern does not work")
	}
	for k := range reviewedInternet {
		if _, ok := c.byKey[k]; !ok {
			t.Errorf("reviewedInternet names %s, which is not an item", k)
		}
	}
	// What the scripts of the omitted entries do is the reason they are left out.
	if _, ok := c.byKey["WPFTweaksBlockAdobeNet"]; ok {
		t.Error("the Adobe host list, which downloads at run time, is offered")
	}
}

// Every upstream function a script calls is one the runner defines.
func TestShimsCoverTheFunctionsScriptsCall(t *testing.T) {
	c := mustLoad(t)
	for _, it := range c.Items {
		for _, def := range []*runDef{it.def} {
			for _, s := range slices.Concat(def.Invoke, def.Undo) {
				for _, call := range shimCall.FindAllString(s.Text, -1) {
					if !slices.Contains(shimmed, call) {
						t.Errorf("%s calls %s, which the runner does not define", it.Key, call)
					}
				}
			}
		}
	}
	for _, fn := range shimmed {
		if !regexp.MustCompile(`(?m)^function `+regexp.QuoteMeta(fn)+` `).MatchString(runnerScript) && !strings.Contains(runnerScript, "function "+fn+" {") {
			t.Errorf("runner.ps1 does not define %s", fn)
		}
	}
	// Every own fix has a case in the runner.
	for key := range ownFixes {
		if !strings.Contains(runnerScript, "'"+key+"'") {
			t.Errorf("runner.ps1 has no step for %s", key)
		}
	}
}

func TestBuildRequestRules(t *testing.T) {
	c := mustLoad(t)
	ok := func(action string, sel []Selection, rp, server bool) *Request {
		t.Helper()
		r, err := c.BuildRequest(action, sel, rp, server)
		if err != nil {
			t.Fatalf("%s %v: %v", action, sel, err)
		}
		return r
	}
	bad := func(action string, sel []Selection, rp, server bool, why string) {
		t.Helper()
		if _, err := c.BuildRequest(action, sel, rp, server); err == nil {
			t.Errorf("accepted: %s", why)
		}
	}
	r := ok(ActionApply, []Selection{{Key: "WPFToggleDarkMode"}, {Key: "WPFTweaksTelemetry"}}, true, false)
	if len(r.Items) != 2 || r.RestorePoint == nil || r.Catalog != c.Upstream.Tag || r.Action != "apply" {
		t.Errorf("request: %+v", r)
	}
	if !slices.Equal(r.Keys(), []string{"WPFToggleDarkMode", "WPFTweaksTelemetry"}) {
		t.Errorf("keys %v", r.Keys())
	}
	bad(ActionApply, nil, false, false, "no items")
	bad("explode", []Selection{{Key: "WPFToggleDarkMode"}}, false, false, "an unknown action")
	bad(ActionApply, []Selection{{Key: "Nope"}}, false, false, "an unknown key")
	bad(ActionApply, []Selection{{Key: "../x"}}, false, false, "a key with a slash")
	bad(ActionApply, []Selection{{Key: "WPFToggleDarkMode"}, {Key: "WPFToggleDarkMode"}}, false, false, "a key twice")
	bad(ActionApply, []Selection{{Key: RestorePointKey}}, false, false, "the restore point as an item")
	bad(ActionCheck, []Selection{{Key: "WPFToggleDarkMode"}}, true, false, "a restore point before a check")
	bad(ActionUndo, []Selection{{Key: "WPFFixesUpdate"}}, false, false, "an undo of a fix that has none")
	bad(ActionUndo, []Selection{{Key: "WPFTweaksDeleteTempFiles"}}, false, false, "an undo of a deletion")
	bad(ActionCheck, []Selection{{Key: "WPFFixesUpdate"}}, false, false, "a check of an item with nothing to read")
	bad(ActionApply, []Selection{{Key: "WPFToggleDarkMode"}}, false, true, "a consumer toggle on a server")
	ok(ActionApply, []Selection{{Key: "WPFTweaksTelemetry"}}, false, true)
	ok(ActionCheck, []Selection{{Key: "WPFToggleDarkMode"}}, false, true)
	tooMany := make([]Selection, 0, 70)
	for _, it := range c.Items {
		if it.Tab == TabDebloat {
			tooMany = append(tooMany, Selection{Key: it.Key})
		}
	}
	for _, it := range c.Items {
		if it.Tab == TabTweaks || it.Tab == TabToggles {
			tooMany = append(tooMany, Selection{Key: it.Key})
		}
	}
	bad(ActionApply, tooMany, false, false, "more than the limit")

	// A combo item needs its setting; undo goes to the default setting; a check asks about every setting.
	bad(ActionApply, []Selection{{Key: "WPFchangedns"}}, false, false, "a DNS provider without a choice")
	bad(ActionApply, []Selection{{Key: "WPFchangedns", Choice: "Nobody"}}, false, false, "a DNS provider that is not in the list")
	r = ok(ActionApply, []Selection{{Key: "WPFchangedns", Choice: "Cloudflare"}}, false, true)
	if d := r.Items[0].DNS; d == nil || d.Primary != "1.1.1.1" || d.Secondary != "1.0.0.1" || d.Reset {
		t.Errorf("cloudflare: %+v", d)
	}
	r = ok(ActionUndo, []Selection{{Key: "WPFchangedns"}}, false, true)
	if d := r.Items[0].DNS; d == nil || !d.Reset {
		t.Errorf("undo of DNS: %+v", d)
	}
	r = ok(ActionCheck, []Selection{{Key: "WPFchangedns"}}, false, true)
	if len(r.Items) < 5 || r.Items[0].Probe != "WPFchangedns#Default" {
		t.Errorf("DNS check probes: %d, first %q", len(r.Items), r.Items[0].Probe)
	}
	r = ok(ActionApply, []Selection{{Key: "WPFMultiplaneOverlay", Choice: "Fully Disabled"}}, false, false)
	if len(r.Items[0].Registry) != 2 || r.Items[0].Registry[0].Want == nil || *r.Items[0].Registry[0].Want != "5" {
		t.Errorf("multiplane: %+v", r.Items[0].Registry)
	}
	r = ok(ActionApply, []Selection{{Key: "WPFMultiplaneOverlay", Choice: "Enabled"}}, false, false)
	if r.Items[0].Registry[0].Want != nil {
		t.Error("the default setting removes the value")
	}
	r = ok(ActionUndo, []Selection{{Key: "WPFMultiplaneOverlay"}}, false, false)
	if r.Items[0].Registry[0].Want != nil || !r.Items[0].Registry[0].HasOrig {
		t.Errorf("undo of multiplane: %+v", r.Items[0].Registry[0])
	}

	// Saved values go to an undo.
	r, err := c.BuildRequest(ActionUndo, []Selection{{Key: "WPFToggleDarkMode", Saved: json.RawMessage(`[{"k":"r"}]`)}}, false, false)
	if err != nil || string(r.Items[0].Saved) != `[{"k":"r"}]` {
		t.Errorf("saved: %v %+v", err, r)
	}
}

func TestScriptCarriesTheRequestAndTheRunner(t *testing.T) {
	c := mustLoad(t)
	r, err := c.BuildRequest(ActionApply, []Selection{{Key: "WPFToggleShowExt"}}, false, false)
	if err != nil {
		t.Fatal(err)
	}
	body, err := r.Script()
	if err != nil {
		t.Fatal(err)
	}
	first, rest, _ := strings.Cut(body, "\n")
	enc := strings.TrimSuffix(strings.TrimPrefix(first, "$EasyRmmRequest = '"), "'")
	raw, err := base64.StdEncoding.DecodeString(enc)
	if err != nil {
		t.Fatal(err)
	}
	var back struct {
		Action string
		Items  []struct{ Key string }
	}
	if err := json.Unmarshal(raw, &back); err != nil || back.Action != "apply" || len(back.Items) != 1 || back.Items[0].Key != "WPFToggleShowExt" {
		t.Errorf("decoded: %v %+v", err, back)
	}
	if rest != runnerScript {
		t.Error("the runner follows the request unchanged")
	}
	if len(body) > 1<<20 {
		t.Errorf("a one-item request is %d bytes", len(body))
	}
	if got := r.Label(c); got != "WinUtil: apply Show file extensions - Enable" && !strings.HasPrefix(got, "WinUtil: apply ") {
		t.Errorf("label %q", got)
	}
	two, _ := c.BuildRequest(ActionCheck, []Selection{{Key: "WPFToggleShowExt"}, {Key: "WPFToggleHiddenFiles"}}, false, false)
	if got := two.Label(c); got != "WinUtil: check 2 items" {
		t.Errorf("label %q", got)
	}
	// All of the catalog at once is still well inside the signed size.
	var all []Selection
	for _, it := range c.Items {
		if it.Reversible && it.choiceDefs == nil && len(all) < MaxItems {
			all = append(all, Selection{Key: it.Key})
		}
	}
	big, _ := c.BuildRequest(ActionApply, all, false, false)
	if b, _ := big.Script(); len(b) > 1<<20 {
		t.Errorf("%d items make a %d-byte body", len(all), len(b))
	}
	if _, err := os.Stat("runner.ps1"); err != nil {
		t.Fatal(err)
	}
}

func TestAppsHavePackageIDs(t *testing.T) {
	c := mustLoad(t)
	a, ok := c.App("7zip")
	if !ok || a.Winget != "7zip.7zip" || a.Choco != "7zip" {
		t.Errorf("7zip: %+v", a)
	}
	if n, ok := c.App("notepadplus"); !ok || n.Winget != "Notepad++.Notepad++" {
		t.Errorf("a winget id with a plus was dropped: %+v", n)
	}
	if _, ok := c.App("nope"); ok {
		t.Error("an unknown app was found")
	}
	for _, a := range c.Apps {
		if a.Winget == "" && a.Choco == "" {
			t.Errorf("%s has no package", a.Key)
		}
		if a.Winget == "na" || a.Choco == "na" {
			t.Errorf("%s: upstream's na was kept", a.Key)
		}
	}
}

func TestParseAndCollapseResults(t *testing.T) {
	out := "step\n" + ResultPrefix + `{"ok":true,"action":"check","catalog":"x","items":[{"key":"A","state":"on"},{"key":"B#One","state":"off","choice":"One"},{"key":"B#Two","state":"on","choice":"Two"},{"key":"C#One","state":"off"},{"key":"C#Two","state":"off"},{"key":"D#One","state":"failed","message":"boom"},{"key":"E#One","state":"unknown"}]}` + "\r\n"
	r, err := parseResult(out)
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]resultItem{}
	for _, it := range collapse(r.Items) {
		got[it.Key] = it
	}
	if got["A"].State != "on" || got["B"].State != "on" || got["B"].Choice != "Two" || got["C"].State != "mixed" ||
		got["D"].State != "failed" || got["D"].Message != "boom" || got["E"].State != "unknown" {
		t.Errorf("%+v", got)
	}
	for _, bad := range []string{"", "no result here", ResultPrefix + "{not json"} {
		if _, err := parseResult(bad); err == nil {
			t.Errorf("%q was read", bad)
		}
	}
	if truncate("héllo", 2) != "h" || truncate("abc", 5) != "abc" {
		t.Error("truncate")
	}
	if !IsServer("Microsoft Windows Server 2025 Standard") || IsServer("Microsoft Windows 11 Pro") {
		t.Error("IsServer")
	}
}
