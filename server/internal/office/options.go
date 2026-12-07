package office

import "time"

// Build is one Office build offered for pinning.
type Build struct {
	// Version is the full build, for example 16.0.20527.20150.
	Version string `json:"version"`
	// ReleaseVersion is Microsoft's release number, for example 2511.
	ReleaseVersion string `json:"releaseVersion,omitempty"`
	// AvailableOn is the date the build was released, YYYY-MM-DD.
	AvailableOn string `json:"availableOn,omitempty"`
}

// FeedChannel is what the release feed says about one channel (WP-O1 fills
// it; the contract only fixes the shape).
type FeedChannel struct {
	LatestVersion string
	Builds        []Build
}

// FeedSnapshot is the release data the options are built from. WP-O1's feed
// client produces it; until then the options use the embedded fallback.
type FeedSnapshot struct {
	AsOf time.Time
	// Stale is true when the snapshot is the last good copy and a refresh
	// failed, or when it is older than the cache allows.
	Stale    bool
	Channels map[string]FeedChannel
}

// FamilyInfo is one card in the first step of the wizard.
type FamilyInfo struct {
	ID          Family    `json:"id"`
	Name        string    `json:"name"`
	Description string    `json:"description"`
	Licensing   Licensing `json:"licensing"`
	// DefaultChannel is the channel used when none is chosen.
	DefaultChannel string `json:"defaultChannel"`
	// SupportsShared says whether shared computer activation applies.
	SupportsShared bool `json:"supportsShared"`
	// EEA says whether the family has EEA "no Teams" product IDs.
	EEA bool `json:"eea"`
}

// ChannelOption is a channel with its builds.
type ChannelOption struct {
	Channel
	LatestVersion string  `json:"latestVersion,omitempty"`
	Builds        []Build `json:"builds"`
}

// RemoveOption is one choice of "Remove older Office first".
type RemoveOption struct {
	ID          RemoveOld `json:"id"`
	Name        string    `json:"name"`
	Description string    `json:"description"`
}

// ExcludeAppSet lists the apps that can be left out of one family.
type ExcludeAppSet struct {
	Family Family       `json:"family"`
	Apps   []ExcludeApp `json:"apps"`
}

// Options is the body of GET /api/v1/software/office/options. The server
// computes it; the console only renders it (ADR-0105 section 3.1). It carries
// no tenant data and is served from memory, so a request makes no outbound
// call.
type Options struct {
	Families    []FamilyInfo    `json:"families"`
	Products    []Product       `json:"products"`
	Channels    []ChannelOption `json:"channels"`
	Languages   []Language      `json:"languages"`
	ExcludeApps []ExcludeAppSet `json:"excludeApps"`
	RemoveOld   []RemoveOption  `json:"removeOld"`
	// MaxLanguages is the most languages one job may install.
	MaxLanguages int `json:"maxLanguages"`
	// DefaultKmsPort is the KMS port used when none is typed.
	DefaultKmsPort int `json:"defaultKmsPort"`
	// FeedAsOf is when the build list was read, RFC 3339; empty when the
	// embedded fallback is in use.
	FeedAsOf string `json:"feedAsOf"`
	// FeedStale is true when no fresh build list is available: the console
	// then offers "Newest" only.
	FeedStale bool `json:"feedStale"`
}

var families = []FamilyInfo{
	{ID: FamilyM365, Name: "Microsoft 365 Apps", Description: "Subscription. Users sign in with their Microsoft 365 account.", Licensing: LicensingSignin, DefaultChannel: "Current", SupportsShared: true, EEA: true},
	{ID: FamilyLTSC2024, Name: "Office LTSC 2024", Description: "Volume licence, activated with KMS. Includes Word, Excel, PowerPoint and Outlook; Visio and Project are add-ons.", Licensing: LicensingVolume, DefaultChannel: "PerpetualVL2024"},
	{ID: FamilyLTSC2021, Name: "Office LTSC 2021", Description: "Volume licence, activated with KMS.", Licensing: LicensingVolume, DefaultChannel: "PerpetualVL2021"},
}

var removeOptions = []RemoveOption{
	{ID: RemoveNone, Name: "Keep other Office versions", Description: "Install beside what is there; the job refuses if another Office would conflict."},
	{ID: RemoveMSI, Name: "Remove old MSI versions (2016 and older)", Description: "Also removes old Visio and Project installed with Windows Installer."},
	{ID: RemoveC2R, Name: "Remove the installed Click-to-Run Office", Description: "Removes every Click-to-Run Office product on the computer, including Visio and Project."},
	{ID: RemoveBoth, Name: "Remove both", Description: "Old MSI Office and the installed Click-to-Run Office."},
}

// BuildOptions assembles the options. feed may be nil: the embedded fallback
// then lists channels, products and languages without builds, and marks the
// feed stale so the console offers "Newest" only.
func BuildOptions(feed *FeedSnapshot) Options {
	o := Options{
		Families:       append([]FamilyInfo(nil), families...),
		Products:       Products(),
		Languages:      Languages(),
		RemoveOld:      append([]RemoveOption(nil), removeOptions...),
		MaxLanguages:   MaxLanguages,
		DefaultKmsPort: DefaultKMSPort,
		FeedStale:      true,
	}
	for _, f := range Families {
		o.ExcludeApps = append(o.ExcludeApps, ExcludeAppSet{Family: f, Apps: ExcludeApps(f)})
	}
	for _, c := range Channels() {
		co := ChannelOption{Channel: c, Builds: []Build{}}
		if feed != nil {
			if fc, ok := feed.Channels[c.ID]; ok {
				co.LatestVersion = fc.LatestVersion
				if fc.Builds != nil {
					co.Builds = append([]Build{}, fc.Builds...)
				}
			}
		}
		o.Channels = append(o.Channels, co)
	}
	if feed != nil {
		o.FeedStale = feed.Stale
		if !feed.AsOf.IsZero() {
			o.FeedAsOf = feed.AsOf.UTC().Format(time.RFC3339)
		}
	}
	return o
}
