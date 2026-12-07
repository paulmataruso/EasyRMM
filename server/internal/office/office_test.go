package office

import (
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// learnProductIDs are the IDs copied from the Learn product-ID page (see
// products.go). The test pins the table to them, so a typo is caught.
var learnProductIDs = []string{
	"O365ProPlusRetail", "O365BusinessRetail", "VisioProRetail", "ProjectProRetail",
	"ProPlus2024Volume", "Standard2024Volume", "ProjectPro2024Volume", "ProjectStd2024Volume", "VisioPro2024Volume", "VisioStd2024Volume",
	"ProPlus2021Volume", "Standard2021Volume", "ProjectPro2021Volume", "ProjectStd2021Volume", "VisioPro2021Volume", "VisioStd2021Volume",
}

func TestProductTable(t *testing.T) {
	var got []string
	for _, p := range Products() {
		got = append(got, p.ID)
	}
	slices.Sort(got)
	want := slices.Clone(learnProductIDs)
	slices.Sort(want)
	if !slices.Equal(got, want) {
		t.Fatalf("products\n got %v\nwant %v", got, want)
	}
	for _, p := range Products() {
		if !p.Family.Valid() || p.Name == "" {
			t.Errorf("%s: bad family or name", p.ID)
		}
		if (p.Family == FamilyM365) != (p.Licensing == LicensingSignin) {
			t.Errorf("%s: licensing %s does not match family %s", p.ID, p.Licensing, p.Family)
		}
		if p.EEAID != "" && p.Role != RoleSuite {
			t.Errorf("%s: only suites have EEA IDs", p.ID)
		}
		if p.Role == RoleSuite && p.Family == FamilyM365 && p.EEAID == "" {
			t.Errorf("%s: a Microsoft 365 suite needs its EEA ID", p.ID)
		}
	}
	if p, _ := ProductByID("O365ProPlusRetail"); p.EEAID != "O365ProPlusEEANoTeamsRetail" {
		t.Errorf("EEA ID for ProPlus: %q", p.EEAID)
	}
	if p, _ := ProductByID("O365BusinessRetail"); p.EEAID != "O365BusinessEEANoTeamsRetail" {
		t.Errorf("EEA ID for Business: %q", p.EEAID)
	}
	if !IsEEAID("O365ProPlusEEANoTeamsRetail") || IsEEAID("O365ProPlusRetail") {
		t.Error("IsEEAID")
	}
	if _, ok := ProductByID("ProPlus2019Volume"); ok {
		t.Error("Office 2019 must not be offered")
	}
	if ODTProductID(Product{ID: "A", EEAID: "B"}, true) != "B" || ODTProductID(Product{ID: "A"}, true) != "A" {
		t.Error("ODTProductID")
	}
}

func TestChannelsLanguagesApps(t *testing.T) {
	wantCh := []string{"Current", "MonthlyEnterprise", "SemiAnnual", "CurrentPreview", "SemiAnnualPreview", "PerpetualVL2024", "PerpetualVL2021"}
	var gotCh []string
	for _, c := range Channels() {
		gotCh = append(gotCh, c.ID)
		if len(c.Families) == 0 {
			t.Errorf("%s: no family", c.ID)
		}
	}
	if !slices.Equal(gotCh, wantCh) {
		t.Errorf("channels %v", gotCh)
	}
	for _, id := range []string{"BetaChannel", "PerpetualVL2019", "Monthly", "Targeted", ""} {
		if _, ok := ChannelByID(id); ok {
			t.Errorf("channel %q must not be offered", id)
		}
	}
	for _, f := range Families {
		if c, ok := ChannelByID(DefaultChannel(f)); !ok || !c.AllowsFamily(f) {
			t.Errorf("default channel of %s", f)
		}
	}
	if len(Languages()) != 95 {
		t.Errorf("languages: %d", len(Languages()))
	}
	seen := map[string]bool{}
	for _, l := range Languages() {
		if l.ID != strings.ToLower(l.ID) || seen[l.ID] {
			t.Errorf("language id %q", l.ID)
		}
		seen[l.ID] = true
	}
	if l, ok := LanguageByID("EN-US"); !ok || l.ID != "en-us" {
		t.Error("LanguageByID is case-insensitive")
	}
	for _, id := range []string{"MatchOS", "MatchInstalled", "xx-yy", "en_us", ""} {
		if _, ok := LanguageByID(id); ok {
			t.Errorf("language %q must not be offered", id)
		}
	}
	for _, id := range []string{"en-gb", "fr-ca", "es-mx"} {
		if l, _ := LanguageByID(id); !l.NoAddon {
			t.Errorf("%s should be marked NoAddon", id)
		}
	}
	wantApps := []string{"Access", "Excel", "Groove", "Lync", "OneNote", "Outlook", "OutlookForWindows", "PowerPoint", "Publisher", "Teams", "Word"}
	var gotApps []string
	for _, a := range ExcludeApps(FamilyM365) {
		gotApps = append(gotApps, a.ID)
	}
	if !slices.Equal(gotApps, wantApps) {
		t.Errorf("apps %v", gotApps)
	}
	for _, a := range ExcludeApps(FamilyLTSC2024) {
		if a.ID == "Teams" || a.ID == "Publisher" {
			t.Errorf("LTSC 2024 offers %s", a.ID)
		}
	}
	if canonicalExcludeApp(FamilyM365, "OneDrive") != "Groove" || canonicalExcludeApp(FamilyM365, "Bogus") != "" ||
		canonicalExcludeApp(FamilyLTSC2024, "Teams") != "" {
		t.Error("canonicalExcludeApp")
	}
	// The copies handed out cannot change the tables.
	Products()[0].ID = "x"
	Channels()[0].Families[0] = "x"
	Languages()[0].ID = "x"
	if learnProductIDs[0] != Products()[0].ID || Channels()[0].Families[0] != FamilyM365 || Languages()[0].ID != "af-za" {
		t.Error("tables were modified through a returned copy")
	}
}

func TestRemoveOldPlan(t *testing.T) {
	for in, want := range map[RemoveOld]RemovePlan{
		"": {}, RemoveNone: {}, RemoveMSI: {RemoveMSI: true}, RemoveC2R: {RemoveAllC2R: true},
		RemoveBoth: {RemoveMSI: true, RemoveAllC2R: true}, "all": {},
	} {
		if got := in.Plan(); got != want {
			t.Errorf("Plan(%q) = %+v", in, got)
		}
	}
	if RemoveOld("all").Valid() || !RemoveOld("").Valid() || !RemoveBoth.Valid() {
		t.Error("Valid")
	}
}

func TestKMSHost(t *testing.T) {
	good := []string{"kms.example.com", "kms", "10.0.0.5", "a-b.c-d.example", "KMS01.corp.local", "0a.example", strings.Repeat("a", 63) + ".com"}
	bad := []string{"", "http://kms.example.com", "kms.example.com/x", "kms.example.com:1688", "-kms.example.com", ".kms", "kms.", "kms..com",
		"[::1]", "::1", "fe80::1", "kms example", "kms;calc", "kms\n", "$(x).com", "\"><Property", "kms-.example", "a.-b.example",
		"999.1.1.1", "1.2.3", "256.1.1.1", "01.2.3.4", "١٢٣.example", "kms_.example", strings.Repeat("a", 254), strings.Repeat("a", 64) + ".com", "1.2.3.4.5"}
	for _, h := range good {
		if !ValidKMSHost(h) {
			t.Errorf("%q should be valid", h)
		}
	}
	for _, h := range bad {
		if ValidKMSHost(h) {
			t.Errorf("%q should be refused", h)
		}
	}
}

// ---- request rules ----

func ltsc24() Request {
	return Request{
		Products: []string{"ProPlus2024Volume"}, Channel: "PerpetualVL2024", Languages: []string{"en-us"},
		AcceptEULA: true,
	}
}

func m365() Request {
	return Request{Products: []string{"O365ProPlusRetail"}, Channel: "Current", Languages: []string{"en-us"}, AcceptEULA: true}
}

func field(t *testing.T, err error) map[string]string {
	t.Helper()
	e, ok := apperr.As(err)
	if !ok || e.Kind != apperr.KindInvalid {
		t.Fatalf("want an invalid error, got %v", err)
	}
	return e.Fields
}

func TestValidateGood(t *testing.T) {
	r, err := Validate(ActionInstall, ltsc24(), Env{})
	if err != nil {
		t.Fatal(err)
	}
	if r.Family != FamilyLTSC2024 || r.Edition != "64" || r.Licensing != LicensingVolume || r.RemoveOld != RemoveNone ||
		r.Activation.Mode != ModeKMS || r.Activation.KMSPort != DefaultKMSPort || !slices.Equal(r.ODTProducts, []string{"ProPlus2024Volume"}) {
		t.Errorf("resolved %+v", r)
	}
	// A channel left empty is filled in.
	in := ltsc24()
	in.Channel = ""
	if r, err = Validate(ActionInstall, in, Env{}); err != nil || r.Channel != "PerpetualVL2024" {
		t.Errorf("default channel: %v %+v", err, r)
	}
	in = m365()
	in.Channel = ""
	if r, err = Validate(ActionInstall, in, Env{}); err != nil || r.Channel != "Current" || r.Activation.Mode != ModeSignin {
		t.Errorf("m365 defaults: %v %+v", err, r)
	}
	// Add-ons, OneDrive spelling, KMS host and port.
	in = ltsc24()
	in.Products = []string{"ProPlus2024Volume", "VisioPro2024Volume", "ProjectStd2024Volume"}
	in.ExcludeApps = []string{"OneDrive", "Groove", "Access"}
	in.Activation = Activation{Mode: ModeKMS, KMSHost: "kms.example.com", KMSPort: 1689}
	in.Version = "16.0.17928.20156"
	r, err = Validate(ActionInstall, in, Env{KnownBuild: func(ch, v string) bool { return ch == "PerpetualVL2024" && v == "16.0.17928.20156" }})
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(r.ExcludeApps, []string{"Groove", "Access"}) || r.Activation.KMSPort != 1689 || len(r.ODTProducts) != 3 {
		t.Errorf("resolved %+v", r)
	}
	// Microsoft 365 with EEA, shared computer activation and a removal.
	in = m365()
	in.Products = []string{"O365BusinessRetail", "VisioProRetail"}
	in.EEA, in.Shared, in.RemoveOld = true, true, RemoveBoth
	r, err = Validate(ActionInstall, in, Env{})
	if err != nil || !slices.Equal(r.ODTProducts, []string{"O365BusinessEEANoTeamsRetail", "VisioProRetail"}) {
		t.Errorf("eea: %v %+v", err, r)
	}
	// An LTSC Visio beside Microsoft 365 Apps uses the Microsoft 365 channel and KMS.
	in = m365()
	in.Products = []string{"O365ProPlusRetail", "VisioPro2024Volume"}
	in.Activation.Mode = ModeKMS
	if r, err = Validate(ActionInstall, in, Env{}); err != nil || r.Family != FamilyM365 || r.Licensing != LicensingVolume {
		t.Errorf("mixed: %v %+v", err, r)
	}
	// LTSC Visio alone may use a Microsoft 365 channel.
	in = Request{Products: []string{"VisioPro2024Volume"}, Channel: "Current", Languages: []string{"en-us"}, AcceptEULA: true}
	if _, err = Validate(ActionInstall, in, Env{}); err != nil {
		t.Errorf("Visio alone on Current: %v", err)
	}
	in.Channel = "PerpetualVL2024"
	if _, err = Validate(ActionInstall, in, Env{}); err != nil {
		t.Errorf("Visio alone on PerpetualVL2024: %v", err)
	}
}

func TestValidateBad(t *testing.T) {
	mod := func(base func() Request, f func(*Request)) Request { r := base(); f(&r); return r }
	cases := []struct {
		name   string
		action Action
		in     Request
		env    Env
		field  string
	}{
		{"unknown action", "format", ltsc24(), Env{}, "action"},
		{"no products", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = nil }), Env{}, "office.products"},
		{"unknown product", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = []string{"ProPlus2019Volume"} }), Env{}, "office.products"},
		{"retail home", ActionInstall, mod(m365, func(r *Request) { r.Products = []string{"Home2024Retail"} }), Env{}, "office.products"},
		{"EEA id named directly", ActionInstall, mod(m365, func(r *Request) { r.Products = []string{"O365ProPlusEEANoTeamsRetail"} }), Env{}, "office.products"},
		{"duplicate product", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = []string{"ProPlus2024Volume", "ProPlus2024Volume"} }), Env{}, "office.products"},
		{"ProPlus and Standard", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = []string{"ProPlus2024Volume", "Standard2024Volume"} }), Env{}, "office.products"},
		{"Visio Pro and Std", ActionInstall, mod(ltsc24, func(r *Request) {
			r.Products = []string{"ProPlus2024Volume", "VisioPro2024Volume", "VisioStd2024Volume"}
		}), Env{}, "office.products"},
		{"Project Pro and Std", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = []string{"ProjectPro2024Volume", "ProjectStd2024Volume"} }), Env{}, "office.products"},
		{"two m365 suites", ActionInstall, mod(m365, func(r *Request) { r.Products = []string{"O365ProPlusRetail", "O365BusinessRetail"} }), Env{}, "office.products"},
		{"LTSC suite with another year's Visio", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = []string{"ProPlus2024Volume", "VisioPro2021Volume"} }), Env{}, "office.products"},
		{"LTSC suite with subscription Visio", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = []string{"ProPlus2024Volume", "VisioProRetail"} }), Env{}, "office.products"},
		{"add-ons of two years", ActionInstall, mod(ltsc24, func(r *Request) { r.Products = []string{"VisioPro2024Volume", "ProjectPro2021Volume"} }), Env{}, "office.products"},
		{"EEA with LTSC", ActionInstall, mod(ltsc24, func(r *Request) { r.EEA = true }), Env{}, "office.eea"},
		{"EEA with Visio only", ActionInstall, mod(m365, func(r *Request) { r.EEA = true; r.Products = []string{"VisioProRetail"} }), Env{}, "office.eea"},
		{"m365 on a long-term channel", ActionInstall, mod(m365, func(r *Request) { r.Channel = "PerpetualVL2024" }), Env{}, "office.channel"},
		{"LTSC 2024 on Current", ActionInstall, mod(ltsc24, func(r *Request) { r.Channel = "Current" }), Env{}, "office.channel"},
		{"LTSC 2024 on the 2021 channel", ActionInstall, mod(ltsc24, func(r *Request) { r.Channel = "PerpetualVL2021" }), Env{}, "office.channel"},
		{"Beta channel", ActionInstall, mod(m365, func(r *Request) { r.Channel = "BetaChannel" }), Env{}, "office.channel"},
		{"legacy channel name", ActionInstall, mod(m365, func(r *Request) { r.Channel = "Monthly" }), Env{}, "office.channel"},
		{"2019 channel", ActionInstall, mod(ltsc24, func(r *Request) { r.Channel = "PerpetualVL2019" }), Env{}, "office.channel"},
		{"change channel needs one", ActionChangeChannel, mod(m365, func(r *Request) { r.Channel = "" }), Env{}, "office.channel"},
		{"version format", ActionInstall, mod(m365, func(r *Request) { r.Version = "latest" }), Env{}, "office.version"},
		{"version injection", ActionInstall, mod(m365, func(r *Request) { r.Version = "16.0.12345.12345\"/><Property" }), Env{}, "office.version"},
		{"version too short", ActionInstall, mod(m365, func(r *Request) { r.Version = "16.0.123.456" }), Env{}, "office.version"},
		{"unicode digits in version", ActionInstall, mod(m365, func(r *Request) { r.Version = "16.0.١٢٣٤٥.12345" }), Env{}, "office.version"},
		{"version not in feed", ActionInstall, mod(m365, func(r *Request) { r.Version = "16.0.12345.12345" }), Env{KnownBuild: func(string, string) bool { return false }}, "office.version"},
		{"version on repair", ActionRepair, mod(m365, func(r *Request) { r.Version = "16.0.12345.12345" }), Env{}, "office.version"},
		{"edition", ActionInstall, mod(m365, func(r *Request) { r.Edition = "128" }), Env{}, "office.edition"},
		{"no languages", ActionInstall, mod(m365, func(r *Request) { r.Languages = nil }), Env{}, "office.languages"},
		{"unknown language", ActionInstall, mod(m365, func(r *Request) { r.Languages = []string{"xx-yy"} }), Env{}, "office.languages"},
		{"MatchOS", ActionInstall, mod(m365, func(r *Request) { r.Languages = []string{"MatchOS"} }), Env{}, "office.languages"},
		{"duplicate language", ActionInstall, mod(m365, func(r *Request) { r.Languages = []string{"en-us", "EN-US"} }), Env{}, "office.languages"},
		{"too many languages", ActionInstall, mod(m365, func(r *Request) {
			for _, l := range Languages()[:11] {
				r.Languages = append(r.Languages, l.ID)
			}
		}), Env{}, "office.languages"},
		{"en-gb with Visio", ActionInstall, mod(m365, func(r *Request) {
			r.Products = []string{"O365ProPlusRetail", "VisioProRetail"}
			r.Languages = []string{"en-gb"}
		}), Env{}, "office.languages"},
		{"unknown app", ActionInstall, mod(m365, func(r *Request) { r.ExcludeApps = []string{"Solitaire"} }), Env{}, "office.excludeApps"},
		{"Teams on LTSC 2024", ActionInstall, mod(ltsc24, func(r *Request) { r.ExcludeApps = []string{"Teams"} }), Env{}, "office.excludeApps"},
		{"removeOld unknown", ActionInstall, mod(m365, func(r *Request) { r.RemoveOld = "all" }), Env{}, "office.removeOld"},
		{"removeOld on update", ActionUpdate, mod(m365, func(r *Request) { r.RemoveOld = RemoveMSI }), Env{}, "office.removeOld"},
		{"removeOld unattended", ActionInstall, mod(m365, func(r *Request) { r.RemoveOld = RemoveC2R }), Env{Unattended: true}, "office.removeOld"},
		{"closeApps unattended", ActionInstall, mod(m365, func(r *Request) { r.CloseApps = true }), Env{Unattended: true}, "office.closeApps"},
		{"kms with m365", ActionInstall, mod(m365, func(r *Request) { r.Activation.Mode = ModeKMS }), Env{}, "office.activation.mode"},
		{"signin with volume", ActionInstall, mod(ltsc24, func(r *Request) { r.Activation.Mode = ModeSignin }), Env{}, "office.activation.mode"},
		{"unknown mode", ActionInstall, mod(ltsc24, func(r *Request) { r.Activation.Mode = "mak" }), Env{}, "office.activation.mode"},
		{"kms host with signin", ActionInstall, mod(m365, func(r *Request) { r.Activation.KMSHost = "kms.example.com" }), Env{}, "office.activation.kmsHost"},
		{"kms host with scheme", ActionInstall, mod(ltsc24, func(r *Request) { r.Activation.KMSHost = "http://kms" }), Env{}, "office.activation.kmsHost"},
		{"kms host option injection", ActionInstall, mod(ltsc24, func(r *Request) { r.Activation.KMSHost = "-evil" }), Env{}, "office.activation.kmsHost"},
		{"kms host ipv6", ActionInstall, mod(ltsc24, func(r *Request) { r.Activation.KMSHost = "::1" }), Env{}, "office.activation.kmsHost"},
		{"kms port zero is default so negative", ActionInstall, mod(ltsc24, func(r *Request) { r.Activation.KMSPort = -1 }), Env{}, "office.activation.kmsPort"},
		{"kms port high", ActionInstall, mod(ltsc24, func(r *Request) { r.Activation.KMSPort = 70000 }), Env{}, "office.activation.kmsPort"},
		{"shared with volume", ActionInstall, mod(ltsc24, func(r *Request) { r.Shared = true }), Env{}, "office.shared"},
		{"no eula on install", ActionInstall, mod(m365, func(r *Request) { r.AcceptEULA = false }), Env{}, "office.acceptEula"},
		{"no eula on update", ActionUpdate, mod(m365, func(r *Request) { r.AcceptEULA = false }), Env{}, "office.acceptEula"},
		{"no eula on change channel", ActionChangeChannel, mod(m365, func(r *Request) { r.AcceptEULA = false }), Env{}, "office.acceptEula"},
		{"kms settings without products", ActionUpdate, Request{AcceptEULA: true, Activation: Activation{KMSHost: "kms"}}, Env{}, "office.activation"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, err := Validate(c.action, c.in, c.env)
			if err == nil {
				t.Fatal("accepted")
			}
			if _, ok := field(t, err)[c.field]; !ok {
				t.Errorf("want a problem on %s, got %v", c.field, field(t, err))
			}
		})
	}
}

func TestValidateNoEULAForRepairAndUninstall(t *testing.T) {
	for _, a := range []Action{ActionRepair, ActionUninstall} {
		if _, err := Validate(a, Request{}, Env{}); err != nil {
			t.Errorf("%s: %v", a, err)
		}
	}
	if _, err := Validate(ActionUpdate, Request{AcceptEULA: true}, Env{}); err != nil {
		t.Errorf("update with no products: %v", err)
	}
	if _, err := Validate(ActionInstall, Request{}, Env{}); err == nil {
		t.Error("install with nothing")
	}
}

// TestEveryProductChannelPair walks every product against every channel with
// a separate statement of the rule, so the pair table cannot drift.
func TestEveryProductChannelPair(t *testing.T) {
	for _, p := range Products() {
		for _, c := range Channels() {
			want := false
			switch {
			case p.Family == FamilyM365:
				want = c.AllowsFamily(FamilyM365)
			case p.Role == RoleSuite:
				want = c.ID == DefaultChannel(p.Family)
			default: // an LTSC Visio or Project alone
				want = c.ID == DefaultChannel(p.Family) || c.AllowsFamily(FamilyM365)
			}
			in := Request{Products: []string{p.ID}, Channel: c.ID, Languages: []string{"en-us"}, AcceptEULA: true}
			_, err := Validate(ActionInstall, in, Env{})
			if (err == nil) != want {
				t.Errorf("%s on %s: allowed=%v want %v (%v)", p.ID, c.ID, err == nil, want, err)
			}
		}
	}
}

// ---- support matrix ----

func TestSupportMatrix(t *testing.T) {
	type row struct {
		name string
		os   OS
		// verdicts for m365, ltsc2024, ltsc2021: "ok", "note" or "no"
		m365, l24, l21 string
	}
	rows := []row{
		{"Windows 11 24H2", OS{Build: 26100}, "ok", "ok", "ok"},
		{"Windows 11 22H2", OS{Build: 22621}, "ok", "ok", "ok"},
		{"Windows 11 LTSC 2024", OS{Build: 26100, LTSC: true}, "ok", "ok", "ok"},
		{"Windows 10 22H2", OS{Build: 19045}, "note", "no", "note"},
		{"Windows 10 LTSC 2021", OS{Build: 19044, LTSC: true}, "note", "ok", "ok"},
		{"Windows 10 LTSC 2019", OS{Build: 17763, LTSC: true}, "no", "ok", "ok"},
		{"Windows 10 LTSC 2016", OS{Build: 14393, LTSC: true}, "no", "no", "no"},
		{"Windows 10 1809 not LTSC", OS{Build: 17763}, "no", "no", "no"},
		{"Windows 10 1507", OS{Build: 10240}, "no", "no", "no"},
		{"Windows 8.1", OS{Build: 9600}, "no", "no", "no"},
		{"Server 2016", OS{Server: true, Build: 14393}, "no", "no", "no"},
		{"Server 2019", OS{Server: true, Build: 17763}, "no", "no", "ok"},
		{"Server 2022", OS{Server: true, Build: 20348}, "note", "ok", "ok"},
		{"Server 2025", OS{Server: true, Build: 26100}, "ok", "ok", "ok"},
		{"Server 2012 R2", OS{Server: true, Build: 9600}, "no", "no", "no"},
		{"Server 23H2 (25398)", OS{Server: true, Build: 25398}, "no", "no", "no"},
		{"unknown", OS{}, "no", "no", "no"},
	}
	for _, r := range rows {
		for i, f := range []Family{FamilyM365, FamilyLTSC2024, FamilyLTSC2021} {
			want := []string{r.m365, r.l24, r.l21}[i]
			v := Support(f, r.os)
			got := "no"
			if v.Allowed && v.Note == "" {
				got = "ok"
			} else if v.Allowed {
				got = "note"
			}
			if got != want {
				t.Errorf("%s / %s: %s (%+v), want %s", r.name, f, got, v, want)
			}
			if !v.Allowed && !strings.HasSuffix(v.Reason, ".") {
				t.Errorf("%s / %s: refusal is not a sentence: %q", r.name, f, v.Reason)
			}
			if v.Allowed && v.Reason != "" || !v.Allowed && v.Note != "" {
				t.Errorf("%s / %s: reason and note mixed up: %+v", r.name, f, v)
			}
		}
	}
	if v := Support("bogus", OS{Build: 26100}); v.Allowed {
		t.Error("unknown family")
	}
}

func TestArchRules(t *testing.T) {
	win11 := OS{Build: 26100}
	if v := Check(FamilyM365, OS{Build: 26100, Arch: "x86"}, "64"); v.Allowed {
		t.Error("64-bit Office on 32-bit Windows")
	}
	if v := Check(FamilyM365, OS{Build: 26100, Arch: "x86"}, "32"); !v.Allowed {
		t.Error("32-bit Office on 32-bit Windows")
	}
	if v := Check(FamilyM365, OS{Build: 26100, Arch: "arm64"}, "32"); v.Allowed {
		t.Error("32-bit Office on Arm")
	}
	if v := Check(FamilyM365, OS{Build: 26100, Arch: "arm64"}, "64"); !v.Allowed {
		t.Error("64-bit Office on Arm Windows 11")
	}
	if CheckArch(OS{Build: 19045, Arch: "arm64"}, "64") == "" || CheckArch(OS{Server: true, Build: 26100, Arch: "arm64"}, "64") == "" {
		t.Error("Arm needs Windows 11 client")
	}
	for _, e := range []string{"32", "64"} {
		if CheckArch(win11, e) != "" {
			t.Errorf("x64 with %s", e)
		}
	}
	if v := Check(FamilyLTSC2024, OS{Server: true, Build: 17763}, "64"); v.Allowed {
		t.Error("Check keeps a refusal")
	}
}

func TestParseOS(t *testing.T) {
	cases := []struct {
		caption, arch string
		build         int
		want          OS
	}{
		{"Microsoft Windows Server 2022 Standard", "64-bit", 20348, OS{Server: true, Build: 20348, Arch: "x64"}},
		{"Windows 10 Enterprise LTSC 2021", "AMD64", 19044, OS{LTSC: true, Build: 19044, Arch: "x64"}},
		{"Microsoft Windows 11 Pro", "ARM64", 26100, OS{Build: 26100, Arch: "arm64"}},
		{"Windows 10 IoT Enterprise LTSB 2016", "x86", 14393, OS{LTSC: true, Build: 14393, Arch: "x86"}},
		{"Windows 11 Pro", "", 22631, OS{Build: 22631, Arch: "x64"}},
	}
	for _, c := range cases {
		if got := ParseOS(c.caption, c.build, c.arch); got != c.want {
			t.Errorf("ParseOS(%q) = %+v, want %+v", c.caption, got, c.want)
		}
	}
}

func TestDescribe(t *testing.T) {
	for _, o := range []OS{
		{Build: 22621}, {Build: 26100, LTSC: true}, {Build: 19045}, {Build: 19044, LTSC: true}, {Build: 17763, LTSC: true},
		{Build: 10240}, {Server: true, Build: 14393}, {Server: true, Build: 17763}, {Server: true, Build: 20348},
		{Server: true, Build: 26100}, {Build: 9600},
	} {
		if o.Describe() == "" {
			t.Errorf("%+v", o)
		}
	}
	if (OS{Build: 19045}).Describe() != "Windows 10" || (OS{Server: true, Build: 20348}).Describe() != "Windows Server 2022" {
		t.Error("Describe")
	}
}

func TestValidateAppliesSupportMatrix(t *testing.T) {
	srv2019 := OS{Server: true, Build: 17763}
	_, err := Validate(ActionInstall, ltsc24(), Env{OS: &srv2019})
	if f := field(t, err); f["office.os"] == "" {
		t.Errorf("LTSC 2024 on Server 2019 accepted: %v", f)
	}
	srv2022 := OS{Server: true, Build: 20348}
	if _, err := Validate(ActionInstall, ltsc24(), Env{OS: &srv2022}); err != nil {
		t.Errorf("LTSC 2024 on Server 2022: %v", err)
	}
	x86 := OS{Build: 26100, Arch: "x86"}
	if _, err := Validate(ActionInstall, m365(), Env{OS: &x86}); err == nil {
		t.Error("64-bit default on 32-bit Windows")
	}
	in := m365()
	in.Edition = "32"
	if _, err := Validate(ActionInstall, in, Env{OS: &x86}); err != nil {
		t.Errorf("32-bit on 32-bit Windows: %v", err)
	}
	// Every family in a mixed job must pass.
	in = m365()
	in.Products = []string{"O365ProPlusRetail", "VisioPro2024Volume"}
	in.Activation.Mode = ModeKMS
	srv2025 := OS{Server: true, Build: 26100}
	if _, err := Validate(ActionInstall, in, Env{OS: &srv2025}); err != nil {
		t.Errorf("mixed on Server 2025: %v", err)
	}
	win10 := OS{Build: 19045}
	if _, err := Validate(ActionInstall, in, Env{OS: &win10}); err == nil {
		t.Error("mixed with LTSC 2024 Visio on plain Windows 10")
	}
}

// ---- options ----

func TestBuildOptions(t *testing.T) {
	o := BuildOptions(nil)
	if !o.FeedStale || o.FeedAsOf != "" || len(o.Products) != 16 || len(o.Channels) != 7 || len(o.Languages) != 95 ||
		len(o.Families) != 3 || len(o.ExcludeApps) != 3 || len(o.RemoveOld) != 4 || o.MaxLanguages != MaxLanguages || o.DefaultKmsPort != 1688 {
		t.Errorf("fallback options: stale=%v asOf=%q counts=%d/%d/%d/%d", o.FeedStale, o.FeedAsOf, len(o.Products), len(o.Channels), len(o.Languages), len(o.Families))
	}
	for _, c := range o.Channels {
		if c.Builds == nil {
			t.Errorf("%s: builds must be an empty list, not null", c.ID)
		}
	}
	at := time.Date(2026, 12, 7, 9, 0, 0, 0, time.FixedZone("x", 3600))
	feed := &FeedSnapshot{AsOf: at, Channels: map[string]FeedChannel{
		"Current": {LatestVersion: "16.0.20527.20150", Builds: []Build{{Version: "16.0.20527.20150", ReleaseVersion: "2511", AvailableOn: "2026-11-17"}}},
	}}
	o = BuildOptions(feed)
	if o.FeedStale || o.FeedAsOf != "2026-12-07T08:00:00Z" {
		t.Errorf("feed fields: %v %q", o.FeedStale, o.FeedAsOf)
	}
	for _, c := range o.Channels {
		if c.ID == "Current" && (c.LatestVersion != "16.0.20527.20150" || len(c.Builds) != 1) {
			t.Errorf("Current: %+v", c)
		}
		if c.ID == "SemiAnnual" && (c.LatestVersion != "" || len(c.Builds) != 0) {
			t.Errorf("SemiAnnual: %+v", c)
		}
	}
	feed.Stale = true
	feed.Channels["Current"].Builds[0].Version = "changed"
	if got := BuildOptions(&FeedSnapshot{Stale: true}); !got.FeedStale || got.FeedAsOf != "" {
		t.Error("stale feed")
	}
	if o.Channels[0].Builds[0].Version == "changed" {
		t.Error("options share the feed's build slice")
	}
}

// ODTSource is empty (Microsoft first, the upload as the fallback) or "uploaded", and reaches the script.
func TestODTSource(t *testing.T) {
	req := func(source string) Request {
		return Request{Products: []string{"ProPlus2024Volume"}, Channel: "PerpetualVL2024", Languages: []string{"en-us"},
			Activation: Activation{Mode: ModeKMS}, AcceptEULA: true, ODTSource: source}
	}
	for _, source := range []string{"", ODTUploaded} {
		r, err := Validate(ActionInstall, req(source), Env{})
		if err != nil {
			t.Fatalf("%q: %v", source, err)
		}
		if got := r.ScriptInput().OdtSource; got != source {
			t.Errorf("script input odtSource = %q, want %q", got, source)
		}
	}
	for _, source := range []string{"download", "UPLOADED", "uploaded ", "../x"} {
		_, err := Validate(ActionInstall, req(source), Env{})
		if e, ok := apperr.As(err); !ok || e.Fields["office.odtSource"] == "" {
			t.Errorf("%q: %v", source, err)
		}
	}
}
