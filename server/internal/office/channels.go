package office

import "slices"

// Channel is an update channel the Office Deployment Tool accepts.
type Channel struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description"`
	// Preview marks a channel whose builds are early looks; shown with a note.
	Preview bool `json:"preview,omitempty"`
	// Families are the families that may use the channel.
	Families []Family `json:"families"`
}

// Channels. Source: "Configuration options for the Office Deployment Tool",
// https://learn.microsoft.com/en-us/microsoft-365-apps/deploy/office-deployment-tool-configuration-options
// (updated 2026-09-29, read 2026-12-07), Channel attribute: BetaChannel,
// CurrentPreview, Current, MonthlyEnterprise, SemiAnnualPreview,
// SemiAnnual; "PerpetualVL2024" for Office LTSC Professional Plus and
// Standard 2024 and "PerpetualVL2021" for the 2021 ones (PerpetualVL2019 is
// out of support). "Deploy Office LTSC 2024"
// (https://learn.microsoft.com/en-us/office/ltsc/2024/deploy) says the
// volume suites use PerpetualVL2024. That Visio and Project LTSC may also use
// Current, MonthlyEnterprise or SemiAnnual (so they can sit beside Microsoft
// 365 Apps) comes from the plan's reading of
// https://learn.microsoft.com/en-us/office/ltsc/2024/update; that page
// returned 404 when re-fetched on 2026-12-07, so the rule is not re-verified.
//
// BetaChannel is a real ODT value but "not a supported build" (same page), so
// it is refused here; the ODT's legacy channel names are not accepted either.
var channels = []Channel{
	{ID: "Current", Name: "Current", Description: "New features as soon as they are ready, monthly.", Families: []Family{FamilyM365}},
	{ID: "MonthlyEnterprise", Name: "Monthly Enterprise", Description: "Monthly updates on a predictable schedule.", Families: []Family{FamilyM365}},
	{ID: "SemiAnnual", Name: "Semi-Annual Enterprise", Description: "Feature updates twice a year.", Families: []Family{FamilyM365}},
	{ID: "CurrentPreview", Name: "Current Channel (Preview)", Description: "Early look at the next Current Channel build.", Preview: true, Families: []Family{FamilyM365}},
	{ID: "SemiAnnualPreview", Name: "Semi-Annual Enterprise (Preview)", Description: "Early look at the next Semi-Annual build.", Preview: true, Families: []Family{FamilyM365}},
	{ID: "PerpetualVL2024", Name: "Long-term (2024)", Description: "Security and quality updates only, for Office LTSC 2024.", Families: []Family{FamilyLTSC2024}},
	{ID: "PerpetualVL2021", Name: "Long-term (2021)", Description: "Security and quality updates only, for Office LTSC 2021.", Families: []Family{FamilyLTSC2021}},
}

// Channels returns a copy of the channel table.
func Channels() []Channel {
	out := slices.Clone(channels)
	for i := range out {
		out[i].Families = slices.Clone(out[i].Families)
	}
	return out
}

// ChannelByID finds a channel.
func ChannelByID(id string) (Channel, bool) {
	for _, c := range channels {
		if c.ID == id {
			return c, true
		}
	}
	return Channel{}, false
}

// AllowsFamily reports whether the channel may be used by family f.
func (c Channel) AllowsFamily(f Family) bool { return slices.Contains(c.Families, f) }

// DefaultChannel is the channel a family installs from when none is chosen:
// Learn says an install with no Channel uses Current.
func DefaultChannel(f Family) string {
	switch f {
	case FamilyLTSC2024:
		return "PerpetualVL2024"
	case FamilyLTSC2021:
		return "PerpetualVL2021"
	}
	return "Current"
}

// ExcludeApp is an app an install can leave out.
type ExcludeApp struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// ExcludeApps. Source: ODT configuration options, ExcludeApp element ID
// attribute, same page as Channels: Access, Excel, Groove, Lync, OneDrive,
// OneNote, Outlook, OutlookForWindows, PowerPoint, Publisher, Teams, Word.
// The page notes: "For OneDrive, use Groove. For Skype for Business, use
// Lync." Both OneDrive and Groove are listed as allowed values; the console
// offers one OneDrive entry whose ID is Groove, and a request that says
// OneDrive is accepted and written as Groove.
var excludeApps = []ExcludeApp{
	{ID: "Access", Name: "Access"},
	{ID: "Excel", Name: "Excel"},
	{ID: "Groove", Name: "OneDrive"},
	{ID: "Lync", Name: "Skype for Business"},
	{ID: "OneNote", Name: "OneNote"},
	{ID: "Outlook", Name: "Outlook (classic)"},
	{ID: "OutlookForWindows", Name: "Outlook (new)"},
	{ID: "PowerPoint", Name: "PowerPoint"},
	{ID: "Publisher", Name: "Publisher"},
	{ID: "Teams", Name: "Teams"},
	{ID: "Word", Name: "Word"},
}

// ExcludeApps returns the apps that can be left out of an install of family
// f. Office LTSC 2024 does not ship Teams ("The Microsoft Teams app isn't
// preinstalled with Office LTSC 2024", Learn: Deploy Office LTSC 2024) and,
// per the plan's reading, has no Publisher (not re-verified on 2026-12-07).
func ExcludeApps(f Family) []ExcludeApp {
	var out []ExcludeApp
	for _, a := range excludeApps {
		if f == FamilyLTSC2024 && (a.ID == "Teams" || a.ID == "Publisher") {
			continue
		}
		out = append(out, a)
	}
	return out
}

// canonicalExcludeApp maps the accepted spellings to the ID written to the
// ODT file, or "" when the app is not allowed for f.
func canonicalExcludeApp(f Family, id string) string {
	if id == "OneDrive" {
		id = "Groove"
	}
	for _, a := range ExcludeApps(f) {
		if a.ID == id {
			return id
		}
	}
	return ""
}
