package winutil

import (
	"encoding/json"
	"fmt"
	"io/fs"
	"regexp"
	"slices"
	"strings"
)

// The tabs of the console, in order.
const (
	TabTweaks   = "tweaks"
	TabToggles  = "toggles"
	TabFeatures = "features"
	TabFixes    = "fixes"
	TabDebloat  = "debloat"
	TabDNS      = "dns"
)

// Kinds of item: what the runner does with it.
const (
	KindTweak   = "tweak"   // registry values, services and script steps; apply, undo, check
	KindToggle  = "toggle"  // a tweak that shows as a switch
	KindCombo   = "combo"   // one of several settings of the same values
	KindFeature = "feature" // Windows optional features (DISM)
	KindFix     = "fix"     // a script step of EasyRMM's own, or an upstream step with no state
	KindAppx    = "appx"    // removal of a packaged app
	KindDNS     = "dns"     // the DNS servers of the adapters
)

// Item is one thing the console offers, drawn from the catalog.
type Item struct {
	Key         string   `json:"key"`
	Label       string   `json:"label"`
	Description string   `json:"description"`
	Group       string   `json:"group"`
	Tab         string   `json:"tab"`
	Kind        string   `json:"kind"`
	Link        string   `json:"link,omitempty"`
	Choices     []Choice `json:"choices,omitempty"`
	// Reversible says undo puts something back. Partial says it does not put everything back: the item has script
	// steps with no counterpart.
	Reversible bool `json:"reversible"`
	Partial    bool `json:"partial,omitempty"`
	// Checkable says a check can read whether the item is in place; an item without it is shown as what the last run
	// of EasyRMM left.
	Checkable bool `json:"checkable"`
	// NeedsUser: part of the item is a user's own setting (HKCU, the user's profile); it is applied to every user's
	// profile on the computer and to new users.
	NeedsUser     bool   `json:"needsUser,omitempty"`
	NeedsReboot   bool   `json:"needsReboot,omitempty"`
	NeedsInternet bool   `json:"needsInternet,omitempty"`
	Caution       bool   `json:"caution,omitempty"`
	Dangerous     bool   `json:"dangerous,omitempty"`
	Warning       string `json:"warning,omitempty"`
	// Servers says the item may be used on a Windows Server.
	Servers bool     `json:"servers"`
	Presets []string `json:"presets,omitempty"`

	def *runDef
	// choiceDefs are the defs of a combo item's choices, by choice.
	choiceDefs map[string]*runDef
}

// Choice is one setting of a combo item.
type Choice struct {
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
}

// App is an application of the Applications tab.
type App struct {
	Key         string `json:"key"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Category    string `json:"category"`
	Choco       string `json:"choco,omitempty"`
	Winget      string `json:"winget,omitempty"`
	Link        string `json:"link,omitempty"`
	FOSS        bool   `json:"foss"`
}

// Omitted is an upstream entry the console does not offer, and why.
type Omitted struct {
	Key    string `json:"key"`
	Label  string `json:"label"`
	Reason string `json:"reason"`
}

// Catalog is everything the console is drawn from.
type Catalog struct {
	Upstream Upstream
	Items    []*Item
	Apps     []App
	Omitted  []Omitted
	// Presets are upstream's lists of keys by name (Standard, Minimal, Advanced).
	Presets map[string][]string
	// RestorePoint is the restore point step, offered as an option of a run.
	restorePoint *runDef

	byKey map[string]*Item
}

// Item finds an item by key.
func (c *Catalog) Item(key string) (*Item, bool) {
	it, ok := c.byKey[key]
	return it, ok
}

// RestorePointKey is the upstream key of the restore point step; the console offers it as an option of a run rather than
// as an item.
const RestorePointKey = "WPFTweaksRestorePoint"

// ownFixes are upstream's buttons whose logic is in its compiled code, not in its data. EasyRMM's runner has its own short
// version of each (runner.ps1), by key. The value says which tab and group the item shows in, whether an undo exists and
// whether the step needs a restart.
var ownFixes = map[string]struct {
	group  string
	undo   bool
	reboot bool
	net    bool
	warn   string
}{
	"WPFFixesUpdate":      {group: "Repair", warn: "Stops the update services and renames the folders where Windows keeps its downloaded updates. Windows rebuilds them, and the update history on the computer starts again."},
	"WPFFixesNetwork":     {group: "Repair", reboot: true, warn: "Clears the DNS cache and resets Winsock and the IP stack. It does not restart the adapters, so the computer stays reachable; the reset takes effect at the next restart."},
	"WPFFixesNTPPool":     {group: "Repair", undo: true, warn: "Sets pool.ntp.org as the time source in place of time.windows.com."},
	"WPFPanelDISM":        {group: "Repair", warn: "Runs System File Checker and DISM RestoreHealth. It can take an hour and needs Windows Update's source or the internet."},
	"WPFWinUtilSSHServer": {group: "Remote Access", undo: true, net: true, warn: "Installs the OpenSSH server feature, starts it and sets it to start automatically. It does not open the firewall beyond what the feature's own rule does."},
	"WPFAddUltPerf":       {group: "Performance Plans", undo: true, warn: "Adds the Ultimate Performance power plan and makes it active. Not for laptops."},
	"WPFRemoveUltPerf":    {group: "Performance Plans", warn: "Removes the Ultimate Performance power plan and makes Balanced active."},
}

// omittedKeys are upstream entries EasyRMM does not offer, with the reason shown in the console.
var omittedKeys = map[string]string{
	"WPFTweaksBlockAdobeNet":       "It downloads a host list from the internet and appends it to the hosts file when it runs. EasyRMM runs nothing it has not pinned.",
	"WPFOOSUbutton":                "It downloads a third-party program and starts it on the screen of a signed-in user.",
	"WPFPanelAutologin":            "It stores a password for automatic sign-in.",
	"WPFFixesWinget":               "It downloads and installs App Installer when it runs. The Applications tab uses the winget that is on the computer.",
	"WPFWinUtilInstallPSProfile":   "It downloads a PowerShell profile from the internet when it runs.",
	"WPFWinUtilUninstallPSProfile": "It belongs to a PowerShell profile EasyRMM does not install.",
	"WPFFeatureInstall":            "A button of upstream's window: every feature is an item here.",
}

// reviewedInternet are the included entries whose scripts call out to the network, with what a person reviewed. Any other
// included script that does is refused by the catalog's test, so that a new upstream step that fetches something is read
// by a person before it is pinned.
var reviewedInternet = map[string]string{
	"WPFTweaksRemoveEdge":     "the undo reinstalls Edge with winget from the winget source",
	"WPFTweaksRemoveOneDrive": "the undo reinstalls OneDrive with winget from the winget source",
	"WPFTweaksWindowsAI":      "uninstalls Copilot with winget; nothing is downloaded",
}

// internetPattern is what the check for network use looks for in a script.
var internetPattern = regexp.MustCompile(`(?i)\b(invoke-webrequest|invoke-restmethod|invoke-expression|iex|irm|iwr|downloadstring|downloadfile|start-bitstransfer|curl|wget|winget|choco|webclient)\b|https?://`)

// userPattern is a script that reads or writes a user's own profile or hive.
var userPattern = regexp.MustCompile(`(?i)HKCU:|\$Env:(LocalAppData|AppData|UserName|OneDrive|UserProfile)\b`)

// shimmed are upstream's own functions (in its compiled code) that its data calls; the runner defines a version of each.
var shimmed = []string{"Invoke-WinUtilExplorerUpdate", "Write-WinUtilLog", "Invoke-WinutilThemeChange"}

var shimCall = regexp.MustCompile(`[A-Za-z]+-(?:WinUtil|Winutil|WPF)\w*`)

// hand tables: what upstream's data does not say.
var (
	dangerous = map[string]string{
		"WPFTweaksRemoveEdge":       "Removes Microsoft Edge. Windows Update can bring it back, and programs that embed its WebView can stop working.",
		"WPFTweaksRemoveOneDrive":   "Uninstalls OneDrive. Files that are only in the cloud are not on the computer, and Known Folder Backup stops.",
		"WPFTweaksWindowsAI":        "Removes Copilot and turns Recall off. Windows Update can bring them back.",
		"WPFTweaksDisableBitLocker": "Decrypts the system drive. The computer stays unprotected until BitLocker is turned on again, and the recovery key EasyRMM holds no longer matches.",
	}
	warnings = map[string]string{
		"WPFTweaksDiskCleanup":     "Runs the component store cleanup with ResetBase. Installed updates can no longer be uninstalled afterwards.",
		"WPFTweaksDeleteTempFiles": "Deletes the files in the temporary folders. It cannot be undone.",
		"WPFTweaksDisableIPv6":     "Turns IPv6 off on every adapter. Anything that relies on IPv6 stops working.",
		"WPFTweaksReservedStorage": "Gives back the disk space Windows reserves for updates; updates can fail on a nearly full disk.",
	}
	reboot = map[string]bool{
		"WPFTweaksSvcHostSplitting": true, "WPFTweaksUTC": true, "WPFTweaksReservedStorage": true, "WPFTweaksWindowsAI": true,
		"WPFTweaksDisableIPv6": true, "WPFTweaksTeredo": true, "WPFToggleDetailedBSoD": true,
		"WPFToggleS3Sleep": true, "WPFMultiplaneOverlay": true, "WPFTweaksDisableExplorerAutoDiscovery": true,
	}
	// serverOK are the tweaks that are meant for a server too; the rest change what a consumer edition shows.
	serverOK = map[string]bool{
		"WPFTweaksServices": true, "WPFTweaksTelemetry": true, "WPFTweaksDeliveryOptimization": true, "WPFTweaksDiskCleanup": true,
		"WPFTweaksDeleteTempFiles": true, "WPFTweaksHiber": true, "WPFTweaksUTC": true, "WPFTweaksTeredo": true,
		"WPFTweaksDisableIPv6": true, "WPFTweaksDisableSearchIndexing": true, "WPFToggleLongPaths": true,
	}
)

// Load reads the vendored data into the catalog.
func Load() (*Catalog, error) { return load(upstreamFS) }

func load(fsys fs.FS) (*Catalog, error) {
	v, err := readVendored(fsys)
	if err != nil {
		return nil, err
	}
	c := &Catalog{Upstream: v.Upstream, byKey: map[string]*Item{}}
	if err := v.decodeFile("preset.json", &c.Presets); err != nil {
		return nil, err
	}
	var dns map[string]upDNS
	if err := v.decodeFile("dns.json", &dns); err != nil {
		return nil, err
	}
	if err := c.loadTweaks(v, dns); err != nil {
		return nil, err
	}
	if err := c.loadFeatures(v); err != nil {
		return nil, err
	}
	if err := c.loadAppx(v); err != nil {
		return nil, err
	}
	if err := c.loadApps(v); err != nil {
		return nil, err
	}
	for name, keys := range c.Presets {
		for _, k := range keys {
			if it, ok := c.byKey[k]; ok {
				it.Presets = append(it.Presets, name)
			}
		}
	}
	for _, it := range c.Items {
		slices.Sort(it.Presets)
	}
	return c, nil
}

// flex reads a JSON string, number or boolean as the text PowerShell would show.
type flex string

func (f *flex) UnmarshalJSON(b []byte) error {
	var s string
	if err := json.Unmarshal(b, &s); err == nil {
		*f = flex(s)
		return nil
	}
	*f = flex(strings.Trim(string(b), `"`))
	return nil
}

type upReg struct {
	Path          string            `json:"Path"`
	Name          string            `json:"Name"`
	Type          string            `json:"Type"`
	Value         *flex             `json:"Value"`
	OriginalValue *flex             `json:"OriginalValue"`
	DefaultValue  *flex             `json:"DefaultValue"`
	Values        map[string]string `json:"Values"`
}

type upSvc struct {
	Name         string `json:"Name"`
	StartupType  string `json:"StartupType"`
	OriginalType string `json:"OriginalType"`
}

type upTweak struct {
	Content           string            `json:"Content"`
	Description       string            `json:"Description"`
	Category          string            `json:"category"`
	Type              string            `json:"Type"`
	Link              string            `json:"link"`
	Registry          []upReg           `json:"registry"`
	Service           []upSvc           `json:"service"`
	InvokeScript      []string          `json:"InvokeScript"`
	UndoScript        []string          `json:"UndoScript"`
	Feature           []string          `json:"feature"`
	Function          string            `json:"function"`
	ComboItems        string            `json:"ComboItems"`
	ComboDescriptions map[string]string `json:"ComboDescriptions"`
}

type upDNS struct {
	Primary    string `json:"Primary"`
	Secondary  string `json:"Secondary"`
	Primary6   string `json:"Primary6"`
	Secondary6 string `json:"Secondary6"`
}

const removeEntry = "<RemoveEntry>"

func (c *Catalog) add(it *Item) { c.Items = append(c.Items, it); c.byKey[it.Key] = it }

func (c *Catalog) omit(key, label, reason string) {
	c.Omitted = append(c.Omitted, Omitted{Key: key, Label: label, Reason: reason})
}

// registrySteps turns upstream's registry entries into the runner's, for the state the item sets (want) and the state undo
// restores. A combo item passes its choice.
func registrySteps(rs []upReg, choice string) ([]regStep, error) {
	out := make([]regStep, 0, len(rs))
	for _, r := range rs {
		s := regStep{Path: r.Path, Name: r.Name, Type: r.Type}
		switch {
		case r.Values != nil:
			v, ok := r.Values[choice]
			if !ok {
				return nil, fmt.Errorf("%s has no value for the choice %q", r.Name, choice)
			}
			if v != removeEntry {
				s.Want = &v
			}
			if r.DefaultValue != nil {
				d := string(*r.DefaultValue)
				s.Orig = &d
			}
			s.HasOrig = true
		default:
			if r.Value == nil {
				s.Want = nil
			} else if string(*r.Value) != removeEntry {
				v := string(*r.Value)
				s.Want = &v
			}
			if r.OriginalValue != nil {
				s.HasOrig = true
				if string(*r.OriginalValue) != removeEntry {
					o := string(*r.OriginalValue)
					s.Orig = &o
				}
			}
		}
		out = append(out, s)
	}
	return out, nil
}

func scripts(list []string) []stepScript {
	var out []stepScript
	for _, s := range list {
		if strings.TrimSpace(s) == "" {
			continue
		}
		out = append(out, stepScript{Text: s, PerUser: userPattern.MatchString(s)})
	}
	return out
}

// finish fills what is derived from the def: the user, internet and undo flags.
func finish(it *Item, d *runDef) {
	it.def = d
	for _, r := range d.Registry {
		if strings.HasPrefix(strings.ToUpper(r.Path), "HKCU:") {
			it.NeedsUser = true
		}
	}
	for _, s := range slices.Concat(d.Invoke, d.Undo) {
		if s.PerUser {
			it.NeedsUser = true
		}
		if internetPattern.MatchString(s.Text) {
			it.NeedsInternet = true
		}
	}
	undoable := len(d.Undo) > 0
	for _, r := range d.Registry {
		undoable = undoable || r.HasOrig
	}
	for _, s := range d.Services {
		undoable = undoable || s.Orig != ""
	}
	it.Reversible = undoable || len(d.Features) > 0 || d.Fix != "" && it.Reversible
	it.Partial = it.Reversible && len(d.Invoke) > len(d.Undo) && len(d.Features) == 0 && d.Fix == ""
	it.Checkable = len(d.Registry) > 0 || len(d.Services) > 0 || len(d.Features) > 0 || len(d.Appx) > 0 || d.DNS != nil
}

func (c *Catalog) loadTweaks(v *vendored, dns map[string]upDNS) error {
	strict, err := lenientJSON(v.files["tweaks.json"])
	if err != nil {
		return err
	}
	order, err := keyOrder(strict)
	if err != nil {
		return fmt.Errorf("winutil: tweaks.json: %w", err)
	}
	var all map[string]upTweak
	if err := json.Unmarshal(strict, &all); err != nil {
		return fmt.Errorf("winutil: tweaks.json: %w", err)
	}
	for _, key := range order {
		t := all[key]
		if why, ok := omittedKeys[key]; ok {
			c.omit(key, t.Content, why)
			continue
		}
		it := &Item{Key: key, Label: t.Content, Description: strings.TrimSpace(t.Description), Link: t.Link,
			Group: tweakGroup(t.Category), Tab: TabTweaks, Kind: KindTweak, Servers: serverOK[key]}
		it.Caution = strings.HasPrefix(t.Category, "z__")
		it.NeedsReboot = reboot[key]
		if w, ok := dangerous[key]; ok {
			it.Dangerous, it.Warning, it.Caution = true, w, true
		} else if w := warnings[key]; w != "" {
			it.Warning = w
		}
		d := &runDef{Key: key, Kind: KindTweak}
		switch t.Type {
		case "":
			// A plain tweak.
		case "Toggle":
			it.Kind, it.Tab, it.Group = KindToggle, TabToggles, "Customize Preferences"
			d.Kind = KindToggle
		case "Combobox":
			if err := c.loadCombo(key, t, it, d, dns); err != nil {
				return err
			}
			continue
		case "Button":
			f, ok := ownFixes[key]
			if !ok {
				return fmt.Errorf("winutil: the upstream button %s (%q) is not classified: add it to ownFixes or omittedKeys", key, t.Content)
			}
			it.Kind, it.Tab, it.Group, d.Kind = KindFix, TabFixes, f.group, KindFix
			it.Reversible = f.undo
			it.NeedsReboot, it.NeedsInternet, it.Warning = f.reboot, f.net, f.warn
			d.Fix = key
			finish(it, d)
			it.Checkable = false
			it.Servers = false
			c.add(it)
			continue
		default:
			return fmt.Errorf("winutil: %s has the unknown type %q", key, t.Type)
		}
		if key == RestorePointKey {
			regs, err := registrySteps(t.Registry, "")
			if err != nil {
				return err
			}
			d.Registry, d.Invoke = regs, scripts(t.InvokeScript)
			c.restorePoint = d
			continue
		}
		regs, err := registrySteps(t.Registry, "")
		if err != nil {
			return fmt.Errorf("winutil: %s: %w", key, err)
		}
		d.Registry = regs
		for _, s := range t.Service {
			d.Services = append(d.Services, svcStep{Name: s.Name, Want: s.StartupType, Orig: s.OriginalType})
		}
		d.Invoke, d.Undo = scripts(t.InvokeScript), scripts(t.UndoScript)
		d.Explorer = slices.ContainsFunc(slices.Concat(d.Invoke, d.Undo), func(s stepScript) bool {
			return strings.Contains(s.Text, "Invoke-WinUtilExplorerUpdate")
		})
		finish(it, d)
		if it.Kind == KindToggle {
			it.Servers = serverOK[key]
		}
		c.add(it)
	}
	return nil
}

// tweakGroup is the heading an upstream category shows under: upstream sorts its caution group last with a "z__" prefix.
func tweakGroup(cat string) string {
	cat = strings.TrimPrefix(cat, "z__")
	return cat
}

// loadCombo reads the two combo boxes upstream has: a registry choice, and the DNS provider.
func (c *Catalog) loadCombo(key string, t upTweak, it *Item, d *runDef, dns map[string]upDNS) error {
	it.Kind, it.Servers = KindCombo, serverOK[key]
	switch key {
	case "WPFMultiplaneOverlay":
		it.Tab, it.Group = TabToggles, "Customize Preferences"
		names := strings.Split(t.ComboItems, "|")
		it.choiceDefs = map[string]*runDef{}
		for _, n := range names {
			regs, err := registrySteps(t.Registry, n)
			if err != nil {
				return fmt.Errorf("winutil: %s: %w", key, err)
			}
			cd := &runDef{Key: key, Kind: KindCombo, Registry: regs}
			it.Choices = append(it.Choices, Choice{Name: n, Description: t.ComboDescriptions[n]})
			it.choiceDefs[n] = cd
		}
		it.Reversible = true
		it.Checkable = true
		it.NeedsReboot = reboot[key]
		it.def = &runDef{Key: key, Kind: KindCombo}
	case "WPFchangedns":
		it.Kind, it.Tab, it.Group, it.Servers = KindDNS, TabDNS, "DNS", true
		it.Choices = []Choice{{Name: "Default", Description: "The servers the network's DHCP hands out."}}
		it.choiceDefs = map[string]*runDef{"Default": {Key: key, Kind: KindDNS, DNS: &dnsDef{Reset: true}}}
		for _, n := range t.ComboItemNames() {
			switch n {
			case "Default", "DHCP", "Fastest":
				continue // DHCP is Default; Fastest benchmarks over the internet, which EasyRMM does not
			}
			p, ok := dns[n]
			if !ok {
				return fmt.Errorf("winutil: dns.json has no provider %q", n)
			}
			it.Choices = append(it.Choices, Choice{Name: n, Description: p.Primary + ", " + p.Secondary})
			it.choiceDefs[n] = &runDef{Key: key, Kind: KindDNS, DNS: &dnsDef{Primary: p.Primary, Secondary: p.Secondary, Primary6: p.Primary6, Secondary6: p.Secondary6}}
		}
		it.Reversible, it.Checkable = true, true
		it.Description = "Sets the DNS servers of every connected adapter. Default hands them back to DHCP."
		it.def = &runDef{Key: key, Kind: KindDNS}
	default:
		return fmt.Errorf("winutil: the upstream combo box %s is not classified", key)
	}
	c.add(it)
	return nil
}

// ComboItemNames is the choices of a combo box whose names are separated by spaces or bars.
func (t upTweak) ComboItemNames() []string {
	return strings.FieldsFunc(t.ComboItems, func(r rune) bool { return r == ' ' || r == '|' })
}

func (c *Catalog) loadFeatures(v *vendored) error {
	strict, err := lenientJSON(v.files["feature.json"])
	if err != nil {
		return err
	}
	order, err := keyOrder(strict)
	if err != nil {
		return fmt.Errorf("winutil: feature.json: %w", err)
	}
	var all map[string]upTweak
	if err := json.Unmarshal(strict, &all); err != nil {
		return fmt.Errorf("winutil: feature.json: %w", err)
	}
	for _, key := range order {
		t := all[key]
		if why, ok := omittedKeys[key]; ok {
			c.omit(key, t.Content, why)
			continue
		}
		it := &Item{Key: key, Label: t.Content, Description: strings.TrimSpace(t.Description), Link: t.Link, Group: t.Category, Servers: true}
		switch {
		case strings.HasPrefix(key, "WPFPanel") && key != "WPFPanelDISM" && key != "WPFPanelAutologin":
			c.omit(key, t.Content, "It opens a window on the screen of a signed-in user; there is nothing for a job to do.")
			continue
		case t.Type == "Button":
			f, ok := ownFixes[key]
			if !ok {
				return fmt.Errorf("winutil: the upstream button %s (%q) is not classified: add it to ownFixes or omittedKeys", key, t.Content)
			}
			it.Kind, it.Tab, it.Group = KindFix, TabFixes, f.group
			it.Reversible, it.NeedsReboot, it.NeedsInternet, it.Warning = f.undo, f.reboot, f.net, f.warn
			d := &runDef{Key: key, Kind: KindFix, Fix: key}
			finish(it, d)
			it.Checkable = false
		case len(t.Feature) > 0:
			it.Kind, it.Tab, it.Group, it.NeedsReboot = KindFeature, TabFeatures, "Features", true
			d := &runDef{Key: key, Kind: KindFeature, Features: t.Feature, Invoke: scripts(t.InvokeScript)}
			finish(it, d)
		case len(t.InvokeScript) > 0:
			it.Kind, it.Tab, it.Group = KindFix, TabFeatures, "Features"
			d := &runDef{Key: key, Kind: KindFix, Invoke: scripts(t.InvokeScript)}
			finish(it, d)
			it.Reversible, it.Checkable = false, false
		default:
			return fmt.Errorf("winutil: the upstream feature %s (%q) has nothing to run", key, t.Content)
		}
		c.add(it)
	}
	return nil
}

type upAppx struct {
	Category    string `json:"Category"`
	Content     string `json:"Content"`
	Description string `json:"Description"`
	PackageID   string `json:"PackageId"`
}

// packageID is what an appx or Chocolatey package name may look like; wingetID also allows + (Notepad++.Notepad++), as the
// software job does.
var (
	packageID = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)
	wingetID  = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$`)
)

func (c *Catalog) loadAppx(v *vendored) error {
	strict, err := lenientJSON(v.files["appx.json"])
	if err != nil {
		return err
	}
	order, err := keyOrder(strict)
	if err != nil {
		return fmt.Errorf("winutil: appx.json: %w", err)
	}
	var all map[string]upAppx
	if err := json.Unmarshal(strict, &all); err != nil {
		return fmt.Errorf("winutil: appx.json: %w", err)
	}
	for _, key := range order {
		a := all[key]
		if !packageID.MatchString(a.PackageID) {
			return fmt.Errorf("winutil: %s has the package id %q", key, a.PackageID)
		}
		it := &Item{Key: key, Label: a.Content, Description: a.Description, Group: a.Category, Tab: TabDebloat, Kind: KindAppx,
			Checkable: true, Caution: true}
		it.def = &runDef{Key: key, Kind: KindAppx, Appx: []string{a.PackageID}}
		c.add(it)
	}
	return nil
}

type upApp struct {
	Category    string `json:"category"`
	Choco       string `json:"choco"`
	Content     string `json:"content"`
	Description string `json:"description"`
	Link        string `json:"link"`
	Winget      string `json:"winget"`
	FOSS        bool   `json:"foss"`
}

func (c *Catalog) loadApps(v *vendored) error {
	strict, err := lenientJSON(v.files["applications.json"])
	if err != nil {
		return err
	}
	order, err := keyOrder(strict)
	if err != nil {
		return fmt.Errorf("winutil: applications.json: %w", err)
	}
	var all map[string]upApp
	if err := json.Unmarshal(strict, &all); err != nil {
		return fmt.Errorf("winutil: applications.json: %w", err)
	}
	for _, key := range order {
		a := all[key]
		app := App{Key: key, Name: a.Content, Description: a.Description, Category: a.Category, Link: a.Link, FOSS: a.FOSS}
		// A Microsoft Store id (msstore:...) is not a package name the software job takes; such an app has its Chocolatey id or none.
		if a.Winget != "" && a.Winget != "na" && wingetID.MatchString(a.Winget) {
			app.Winget = a.Winget
		}
		// Chocolatey ids may be several, separated by semicolons (a program and what it needs); each is one package.
		if a.Choco != "" && a.Choco != "na" {
			ok := true
			for _, id := range strings.Split(a.Choco, ";") {
				ok = ok && packageID.MatchString(id)
			}
			if !ok {
				return fmt.Errorf("winutil: %s has the Chocolatey id %q", key, a.Choco)
			}
			app.Choco = a.Choco
		}
		if app.Winget == "" && app.Choco == "" {
			continue
		}
		c.Apps = append(c.Apps, app)
	}
	return nil
}

// App finds an application by key.
func (c *Catalog) App(key string) (App, bool) {
	for _, a := range c.Apps {
		if a.Key == key {
			return a, true
		}
	}
	return App{}, false
}
