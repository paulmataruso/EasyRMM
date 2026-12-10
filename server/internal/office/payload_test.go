package office

import (
	"strings"
	"testing"
)

func TestPayloadFiles(t *testing.T) {
	files, ok := PayloadFiles("64", "16.0.20625.20206", []string{"en-us", "de-de"})
	if !ok {
		t.Fatal("refused")
	}
	var names []string
	for _, f := range files {
		names = append(names, f.Name)
		if !ValidPayloadName(f.Name) {
			t.Errorf("%s is not a valid payload name", f.Name)
		}
	}
	// The layout read from Microsoft's CDN on 2026-12-10.
	want := []string{
		"Office/Data/v64.cab",
		"Office/Data/v64_16.0.20625.20206.cab",
		"Office/Data/16.0.20625.20206/i640.cab",
		"Office/Data/16.0.20625.20206/s640.cab",
		"Office/Data/16.0.20625.20206/stream.x64.x-none.dat",
		"Office/Data/16.0.20625.20206/i641033.cab",
		"Office/Data/16.0.20625.20206/s641033.cab",
		"Office/Data/16.0.20625.20206/stream.x64.en-us.dat",
		"Office/Data/16.0.20625.20206/i641031.cab",
		"Office/Data/16.0.20625.20206/s641031.cab",
		"Office/Data/16.0.20625.20206/stream.x64.de-de.dat",
	}
	if strings.Join(names, "\n") != strings.Join(want, "\n") {
		t.Errorf("names:\n%s", strings.Join(names, "\n"))
	}
	// The language manifests are optional (the CDN has them for some languages only), the streams are not.
	for _, f := range files {
		if f.Optional != (strings.Contains(f.Name, "/i64") && !strings.HasSuffix(f.Name, "i640.cab") || strings.Contains(f.Name, "/s64") && !strings.HasSuffix(f.Name, "s640.cab")) {
			t.Errorf("optional is wrong for %s", f.Name)
		}
	}
	// 32-bit has its own names; a language the CDN has no manifests for has its stream only.
	x86, _ := PayloadFiles("32", "16.0.20625.20206", []string{"yo-ng"})
	if len(x86) != 6 || x86[4].Name != "Office/Data/16.0.20625.20206/stream.x86.x-none.dat" || x86[5].Name != "Office/Data/16.0.20625.20206/stream.x86.yo-ng.dat" {
		t.Errorf("32-bit: %+v", x86)
	}
	for _, bad := range []struct {
		build string
		langs []string
	}{
		{"16.0.1", []string{"en-us"}},
		{"../../x", []string{"en-us"}},
		{"16.0.20625.20206", nil},
		{"16.0.20625.20206", []string{"xx-yy"}},
		{"16.0.20625.20206", []string{"en-us", "EN-US"}},
	} {
		if _, ok := PayloadFiles("64", bad.build, bad.langs); ok {
			t.Errorf("accepted %+v", bad)
		}
	}
}

func TestValidPayloadName(t *testing.T) {
	for _, n := range []string{"Office/Data/v64.cab", "Office/Data/16.0.1.2/stream.x64.x-none.dat"} {
		if !ValidPayloadName(n) {
			t.Errorf("refused %s", n)
		}
	}
	for _, n := range []string{"", "Office/Data/../../etc/passwd", "/Office/Data/x", "Office/Data/a b", "Office\\Data\\x", "Office/Data//x", "Other/Data/x", "Office/Data/x?y=1", strings.Repeat("Office/Data/a", 20)} {
		if ValidPayloadName(n) {
			t.Errorf("accepted %q", n)
		}
	}
}

func TestSourceValidation(t *testing.T) {
	req := func(source string) Request {
		return Request{Products: []string{"ProPlus2024Volume"}, Languages: []string{"en-us"}, Source: source,
			Activation: Activation{Mode: ModeKMS}, AcceptEULA: true}
	}
	r, err := Validate(ActionInstall, req(SourceEasyRMM), Env{})
	if err != nil || r.Source != SourceEasyRMM {
		t.Fatalf("easyrmm: %v %+v", err, r)
	}
	if r, err = Validate(ActionInstall, req(SourceMicrosoft), Env{}); err != nil || r.Source != "" {
		t.Fatalf("microsoft is the default and is not carried: %v %q", err, r.Source)
	}
	if _, err = Validate(ActionInstall, req("cdn"), Env{}); err == nil {
		t.Error("an unknown source accepted")
	}
	// The files matter only to an install.
	if r, err = Validate(ActionUpdate, req(SourceEasyRMM), Env{}); err != nil || r.Source != "" {
		t.Fatalf("update: %v %q", err, r.Source)
	}
	// The argument carries the manifest and the staged build, never a server address or a secret.
	r, _ = Validate(ActionInstall, req(SourceEasyRMM), Env{})
	if arg, err := r.ScriptArg(60); err != nil || arg == "" {
		t.Fatal(err)
	}
}
