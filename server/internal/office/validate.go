package office

import (
	"regexp"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Action is what an Office job does.
type Action string

// The actions of an Office job (ADR-0105 D1).
const (
	ActionInstall       Action = "install"
	ActionUpdate        Action = "update"
	ActionUninstall     Action = "uninstall"
	ActionRepair        Action = "repair"
	ActionChangeChannel Action = "change_channel"
)

// Valid reports whether a is a known action.
func (a Action) Valid() bool {
	switch a {
	case ActionInstall, ActionUpdate, ActionUninstall, ActionRepair, ActionChangeChannel:
		return true
	}
	return false
}

func (a Action) needsEULA() bool {
	return a == ActionInstall || a == ActionUpdate || a == ActionChangeChannel
}

// RemoveOld says what to remove before installing.
type RemoveOld string

// The removeOld values. They map to the two real ODT operations (Learn, ODT
// configuration options): `<RemoveMSI/>` removes 2007 to 2016 Office, Visio
// and Project installed by Windows Installer (an IgnoreProduct keeps one),
// and `<Remove All="TRUE"/>` removes every Click-to-Run Office product
// including Visio and Project, never MSI ("Remove existing versions of Office
// before installing Office LTSC 2024": use Remove for 2019, which is
// Click-to-Run, and RemoveMSI for 2016 and earlier).
const (
	RemoveNone RemoveOld = "none"
	RemoveMSI  RemoveOld = "msi"
	RemoveC2R  RemoveOld = "c2r"
	RemoveBoth RemoveOld = "both"
)

// RemovePlan is the ODT elements a RemoveOld value turns into.
type RemovePlan struct {
	// RemoveMSI adds `<RemoveMSI/>`.
	RemoveMSI bool
	// RemoveAllC2R adds `<Remove All="TRUE"/>`.
	RemoveAllC2R bool
}

// Plan maps the value to its ODT elements; an unknown value maps to nothing.
func (r RemoveOld) Plan() RemovePlan {
	switch r {
	case RemoveMSI:
		return RemovePlan{RemoveMSI: true}
	case RemoveC2R:
		return RemovePlan{RemoveAllC2R: true}
	case RemoveBoth:
		return RemovePlan{RemoveMSI: true, RemoveAllC2R: true}
	}
	return RemovePlan{}
}

// Valid reports whether r is one of the four values; empty counts as none.
func (r RemoveOld) Valid() bool {
	switch r {
	case "", RemoveNone, RemoveMSI, RemoveC2R, RemoveBoth:
		return true
	}
	return false
}

// Activation modes.
const (
	ModeSignin = "signin"
	ModeKMS    = "kms"
)

// DefaultKMSPort is the port a KMS host listens on unless told otherwise.
const DefaultKMSPort = 1688

// Activation is how the install is activated.
type Activation struct {
	// Mode is "signin" (Microsoft 365: users sign in) or "kms" (volume).
	Mode string `json:"mode"`
	// KMSHost is a host name or IPv4 address; empty means DNS auto-discovery.
	KMSHost string `json:"kmsHost,omitempty"`
	// KMSPort is 1 to 65535; 0 means the default, 1688.
	KMSPort int `json:"kmsPort,omitempty"`
	// SavedFrom is the catalog entry the choices came from (audit only).
	SavedFrom string `json:"savedFrom,omitempty"`
}

// Request is the `office` object of a software job (`manager:"office"`).
// Server rules are in Validate.
type Request struct {
	Products    []string   `json:"products"`
	Channel     string     `json:"channel,omitempty"`
	Version     string     `json:"version,omitempty"`
	Edition     string     `json:"edition,omitempty"`
	Languages   []string   `json:"languages,omitempty"`
	ExcludeApps []string   `json:"excludeApps,omitempty"`
	EEA         bool       `json:"eea,omitempty"`
	RemoveOld   RemoveOld  `json:"removeOld,omitempty"`
	CloseApps   bool       `json:"closeApps,omitempty"`
	Shared      bool       `json:"shared,omitempty"`
	Activation  Activation `json:"activation"`
	AcceptEULA  bool       `json:"acceptEula,omitempty"`
	// ODTSource is where the device gets the Office Deployment Tool: empty
	// is Microsoft's download first, with the operator's uploaded tool as the
	// fallback when there is one (WP-O6); "uploaded" uses the uploaded tool
	// and never downloads.
	ODTSource string `json:"odtSource,omitempty"`
	// Source is where the Office files come from: empty or "microsoft" is
	// Microsoft's CDN, "easyrmm" the copy the server keeps and the agent stages
	// on the computer (payload.go). It matters only to an install.
	Source string `json:"source,omitempty"`
}

// The Source values.
const (
	SourceMicrosoft = "microsoft"
	SourceEasyRMM   = "easyrmm"
)

// ODTUploaded is the ODTSource that uses the operator's uploaded tool.
const ODTUploaded = "uploaded"

// Resolved is a validated request with every choice made explicit: the
// product IDs as the ODT writes them (EEA forms swapped in), the channel and
// edition filled in, languages lower-cased and ExcludeApp IDs canonical. The
// job sends it to the device script as the one JSON argument (ADR-0105 D2).
type Resolved struct {
	Action Action
	Family Family
	// Families holds every family in the job (an add-on may belong to a
	// different family than the suite).
	Families []Family
	Request
	// ODTProducts are Request.Products as the ODT writes them.
	ODTProducts []string
	// Licensing is volume when any product is volume, otherwise signin.
	Licensing Licensing
	// Payload is the server's copy of the files, set by the job service
	// (never from a request) when Source is easyrmm.
	Payload *agentproto.OfficePayload `json:"-"`
}

// Env carries what the rules need that the contract does not own.
type Env struct {
	// OS is the target computer; nil skips the support matrix (the options
	// preview). Jobs always pass it.
	OS *OS
	// KnownBuild reports whether version is a build of channel in the release
	// feed (WP-O1). Nil means only the format is checked.
	KnownBuild func(channel, version string) bool
	// Unattended is set for a saved catalog entry or a policy use: only
	// closeApps=false and removeOld=none are allowed (ADR-0105 D9).
	Unattended bool
}

var (
	versionRe = regexp.MustCompile(`^16\.0\.\d{4,6}\.\d{4,6}$`)
	// hostRe: letters, digits, dot, hyphen; starts with a letter or digit.
	hostRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9.-]*$`)
	ipv4Re = regexp.MustCompile(`^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$`)
)

// ValidKMSHost reports whether h is a host name or an IPv4 address with no
// scheme, path, port or IPv6 literal, at most 253 characters, not starting or
// ending with a dot or hyphen. ASCII only (the regex rejects Unicode digits).
func ValidKMSHost(h string) bool {
	if h == "" || len(h) > 253 || !hostRe.MatchString(h) {
		return false
	}
	if strings.HasSuffix(h, ".") || strings.HasSuffix(h, "-") || strings.Contains(h, "..") {
		return false
	}
	if m := ipv4Re.FindStringSubmatch(h); m != nil {
		for _, o := range m[1:] {
			if len(o) > 3 || (len(o) > 1 && o[0] == '0') || atoi(o) > 255 {
				return false
			}
		}
		return true
	}
	// A name made only of digits and dots that is not an IPv4 address is
	// refused ("999.1", "1.2.3"): it would be read as an address.
	onlyNumeric := true
	for _, r := range h {
		if r != '.' && (r < '0' || r > '9') {
			onlyNumeric = false
			break
		}
	}
	if onlyNumeric {
		return false
	}
	for _, label := range strings.Split(h, ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
	}
	return true
}

func atoi(s string) int {
	n := 0
	for _, r := range s {
		n = n*10 + int(r-'0')
	}
	return n
}

// Validate applies every server rule of ADR-0105 section 3.2 to the request
// for action and returns the resolved form. Problems come back as an
// apperr invalid error keyed `office.<field>`; the first problem per field is
// kept.
func Validate(action Action, in Request, env Env) (*Resolved, error) {
	f := apperr.Fields{}
	if !action.Valid() {
		f.Add("action", "Choose install, update, uninstall, repair or change channel.")
		return nil, f.Err()
	}
	r := &Resolved{Action: action, Request: in}
	r.Products = slices.Clone(in.Products)
	r.Languages = nil
	r.ExcludeApps = nil

	validateProducts(f, action, r)
	validateChannel(f, action, r)
	validateVersion(f, action, r, env)
	validateEdition(f, r)
	validateLanguages(f, action, r, in)
	validateApps(f, r, in)
	validateRemoveOld(f, action, r, in, env)
	validateActivation(f, action, r, in)
	switch {
	case in.Source != "" && in.Source != SourceMicrosoft && in.Source != SourceEasyRMM:
		f.Add("office.source", "Choose Microsoft or EasyRMM as the source of the Office files.")
	case action != ActionInstall || in.Source == SourceMicrosoft:
		r.Source = "" // the files matter only to an install; Microsoft is the default
	}
	if in.ODTSource != "" && in.ODTSource != ODTUploaded {
		f.Add("office.odtSource", "Choose Microsoft's download or the uploaded tool.")
	}
	if env.Unattended && in.CloseApps {
		f.Add("office.closeApps", "A saved package or policy cannot close open Office apps; run it as a one-off job instead.")
	}
	if action.needsEULA() && !in.AcceptEULA {
		f.Add("office.acceptEula", "Accept Microsoft's licence terms for these computers first.")
	}
	if len(f) == 0 && env.OS != nil {
		validateOS(f, r, *env.OS)
	}
	if err := f.Err(); err != nil {
		return nil, err
	}
	return r, nil
}

func validateProducts(f apperr.Fields, action Action, r *Resolved) {
	ids := r.Products
	if len(ids) == 0 {
		// Update, repair and uninstall act on what is installed.
		if action == ActionInstall || action == ActionChangeChannel {
			f.Add("office.products", "Choose at least one Office product.")
		}
		return
	}
	if len(ids) > len(products) {
		f.Add("office.products", "Too many products.")
		return
	}
	var suite *Product
	byRole := map[Role]Product{}
	seen := map[string]bool{}
	for _, id := range ids {
		if IsEEAID(id) {
			f.Add("office.products", "Name the normal product and turn on the EEA option; the EEA product ID is chosen for you.")
			return
		}
		p, ok := ProductByID(id)
		if !ok {
			f.Add("office.products", "That Office product is not offered.")
			return
		}
		if seen[id] {
			f.Add("office.products", "Each product can be listed once.")
			return
		}
		seen[id] = true
		if prev, dup := byRole[p.Role]; dup {
			f.Add("office.products", "Choose only one of "+prev.Name+" and "+p.Name+".")
			return
		}
		byRole[p.Role] = p
		if p.Role == RoleSuite {
			cp := p
			suite = &cp
		}
		r.ODTProducts = append(r.ODTProducts, ODTProductID(p, r.EEA))
		if p.Licensing == LicensingVolume {
			r.Licensing = LicensingVolume
		}
	}
	if r.Licensing == "" {
		r.Licensing = LicensingSignin
	}
	// Families and mixing. One suite family per job; an add-on may belong to a
	// different family only when it is an LTSC Visio or Project beside Microsoft
	// 365 Apps, or beside nothing.
	r.Family = ""
	famSeen := map[Family]bool{}
	for _, id := range ids {
		p, _ := ProductByID(id)
		if !famSeen[p.Family] {
			famSeen[p.Family] = true
			r.Families = append(r.Families, p.Family)
		}
	}
	if suite != nil {
		r.Family = suite.Family
		for _, id := range ids {
			p, _ := ProductByID(id)
			if !p.Role.Addon() || p.Family == suite.Family {
				continue
			}
			if suite.Family == FamilyM365 && p.Licensing == LicensingVolume {
				continue // an LTSC add-on beside Microsoft 365 Apps, on its channel
			}
			f.Add("office.products", p.Name+" cannot be installed with "+suite.Name+".")
			return
		}
	} else {
		// Add-ons only: all of one family, or LTSC add-ons of one year.
		if len(famSeen) > 1 {
			f.Add("office.products", "Visio and Project from different Office versions cannot be installed together.")
			return
		}
		r.Family = r.Families[0]
	}
	if r.EEA {
		eeaHit := false
		for _, id := range ids {
			if p, _ := ProductByID(id); p.EEAID != "" {
				eeaHit = true
			}
		}
		if !eeaHit {
			f.Add("office.eea", "The EEA option applies to Microsoft 365 Apps for enterprise or business only, not to Office LTSC.")
		}
	}
}

// channelAllowed reports whether channel c may carry the job's products. A
// Microsoft 365 job (a subscription suite, possibly with LTSC Visio or
// Project beside it) needs a Microsoft 365 channel; an LTSC suite needs its
// own long-term channel; LTSC Visio and Project alone may use either their
// long-term channel or a Microsoft 365 one (ADR-0105 section 3.2).
func channelAllowed(r *Resolved, c Channel) bool {
	switch {
	case r.Family == "", c.AllowsFamily(r.Family):
		return true
	case r.Family == FamilyM365:
		return false
	}
	return onlyAddons(r) && c.AllowsFamily(FamilyM365)
}

func validateChannel(f apperr.Fields, action Action, r *Resolved) {
	ch := r.Channel
	if ch == "" {
		if action == ActionChangeChannel {
			f.Add("office.channel", "Choose the channel to change to.")
			return
		}
		if r.Family != "" {
			r.Channel = DefaultChannel(r.Family)
		}
		return
	}
	c, ok := ChannelByID(ch)
	if !ok {
		f.Add("office.channel", "That update channel is not offered.")
		return
	}
	if !channelAllowed(r, c) {
		if strings.HasPrefix(c.ID, "PerpetualVL") {
			f.Add("office.channel", "The long-term channels are for the matching Office LTSC volume products only.")
		} else {
			f.Add("office.channel", "Office LTSC uses its long-term channel; Current, Monthly Enterprise and Semi-Annual are for Microsoft 365 Apps.")
		}
	}
}

func onlyAddons(r *Resolved) bool {
	if len(r.Products) == 0 {
		return false
	}
	for _, id := range r.Products {
		if p, _ := ProductByID(id); !p.Role.Addon() {
			return false
		}
	}
	return true
}

func validateVersion(f apperr.Fields, action Action, r *Resolved, env Env) {
	v := r.Version
	if v == "" {
		return
	}
	if action == ActionUninstall || action == ActionRepair {
		f.Add("office.version", "A version is only used when installing, updating or changing channel.")
		return
	}
	if !versionRe.MatchString(v) {
		f.Add("office.version", "A version looks like 16.0.12345.12345, or leave it empty for the newest.")
		return
	}
	if env.KnownBuild != nil && !env.KnownBuild(r.Channel, v) {
		f.Add("office.version", "That build is not in the release list for this channel; choose Newest or a listed build.")
	}
}

func validateEdition(f apperr.Fields, r *Resolved) {
	switch r.Edition {
	case "":
		r.Edition = "64"
	case "32", "64":
	default:
		f.Add("office.edition", "Choose 32-bit or 64-bit.")
	}
}

func validateLanguages(f apperr.Fields, action Action, r *Resolved, in Request) {
	if len(in.Languages) == 0 {
		if action == ActionInstall {
			f.Add("office.languages", "Choose at least one language.")
		}
		return
	}
	if len(in.Languages) > MaxLanguages {
		f.Add("office.languages", "Choose at most 10 languages.")
		return
	}
	hasAddon := false
	for _, id := range r.Products {
		if p, _ := ProductByID(id); p.Role.Addon() {
			hasAddon = true
		}
	}
	seen := map[string]bool{}
	for _, id := range in.Languages {
		l, ok := LanguageByID(id)
		if !ok {
			f.Add("office.languages", "That language is not offered.")
			return
		}
		if seen[l.ID] {
			f.Add("office.languages", "Each language can be listed once.")
			return
		}
		seen[l.ID] = true
		if hasAddon && l.NoAddon {
			f.Add("office.languages", l.Name+" is not available in Visio or Project.")
			return
		}
		r.Languages = append(r.Languages, l.ID)
	}
}

func validateApps(f apperr.Fields, r *Resolved, in Request) {
	if len(in.ExcludeApps) == 0 {
		return
	}
	fam := r.Family
	if fam == "" {
		fam = FamilyM365
	}
	seen := map[string]bool{}
	for _, id := range in.ExcludeApps {
		c := canonicalExcludeApp(fam, id)
		if c == "" {
			f.Add("office.excludeApps", "That app cannot be left out of this product.")
			return
		}
		if seen[c] {
			continue
		}
		seen[c] = true
		r.ExcludeApps = append(r.ExcludeApps, c)
	}
}

func validateRemoveOld(f apperr.Fields, action Action, r *Resolved, in Request, env Env) {
	if !in.RemoveOld.Valid() {
		f.Add("office.removeOld", "Choose none, old MSI versions, the Click-to-Run Office, or both.")
		return
	}
	if in.RemoveOld == "" {
		r.RemoveOld = RemoveNone
	}
	if r.RemoveOld != RemoveNone && action != ActionInstall {
		f.Add("office.removeOld", "Removing older Office is only done while installing.")
		return
	}
	if env.Unattended && r.RemoveOld != RemoveNone {
		f.Add("office.removeOld", "A saved package or policy cannot remove other Office versions; run it as a one-off job instead.")
	}
}

func validateActivation(f apperr.Fields, action Action, r *Resolved, in Request) {
	a := in.Activation
	// A job that does not install does not activate.
	if len(r.Products) == 0 {
		if a.KMSHost != "" || a.KMSPort != 0 || in.Shared {
			f.Add("office.activation", "Activation settings need the products to be named.")
		}
		return
	}
	volume := r.Licensing == LicensingVolume
	switch a.Mode {
	case "":
		r.Activation.Mode = ModeSignin
		if volume {
			r.Activation.Mode = ModeKMS
		}
	case ModeSignin:
		if volume {
			f.Add("office.activation.mode", "Volume-licensed Office activates with KMS, not by signing in.")
			return
		}
	case ModeKMS:
		if !volume {
			f.Add("office.activation.mode", "KMS is for volume-licensed products; Microsoft 365 Apps signs in.")
			return
		}
	default:
		f.Add("office.activation.mode", "Choose sign-in or KMS.")
		return
	}
	if r.Activation.Mode == ModeSignin && (a.KMSHost != "" || a.KMSPort != 0) {
		f.Add("office.activation.kmsHost", "A KMS host is only used with KMS activation.")
		return
	}
	if a.KMSHost != "" && !ValidKMSHost(a.KMSHost) {
		f.Add("office.activation.kmsHost", "Use a host name or IPv4 address only: no http://, path, port or IPv6.")
		return
	}
	if a.KMSPort < 0 || a.KMSPort > 65535 {
		f.Add("office.activation.kmsPort", "The port is 1 to 65535.")
		return
	}
	if r.Activation.Mode == ModeKMS && a.KMSPort == 0 {
		r.Activation.KMSPort = DefaultKMSPort
	}
	if in.Shared && volume {
		f.Add("office.shared", "Shared computer activation is for Microsoft 365 Apps only.")
	}
	if len(a.SavedFrom) > 64 {
		f.Add("office.activation.savedFrom", "Not a catalog entry.")
	}
}

func validateOS(f apperr.Fields, r *Resolved, o OS) {
	if r.Family == "" {
		return
	}
	// Every family in the job must pass; Check reports the first refusal.
	for _, fam := range r.Families {
		if v := Check(fam, o, r.Edition); !v.Allowed {
			f.Add("office.os", v.Reason)
			return
		}
	}
}
