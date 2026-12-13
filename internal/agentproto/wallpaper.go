package agentproto

import "strings"

// WallpaperPolicy is the server's answer while a technician has a remote
// desktop session open on the device: the agent shows the device's details
// on the console user's desktop for as long as it is there. Absent means no
// session, or the organization switched the feature off, and the agent puts
// the user's own wallpaper back.
type WallpaperPolicy struct {
	// Sessions is how many desktop sessions are open (one or more).
	Sessions int `json:"sessions"`
	// RDPSessions is how many Remote Desktop app sessions EasyRMM brokered
	// to the device are open (ADR-0107). The agent draws on those sessions
	// only: the ones whose client is its own relay (the loopback address).
	// Zero with Sessions above zero means the console session alone.
	RDPSessions int `json:"rdpSessions,omitempty"`
	// Technician is the display name of the person who opened the latest
	// one; empty when the server does not know.
	Technician   string `json:"technician,omitempty"`
	Organization string `json:"organization,omitempty"`
	Site         string `json:"site,omitempty"`
}

// MaxWallpaperText bounds each name the policy carries.
const MaxWallpaperText = 200

// Clean returns the policy an agent acts on: names cut to MaxWallpaperText
// characters with control characters removed. A nil policy, or one that
// counts no session, is nil: the agent restores.
func (p *WallpaperPolicy) Clean() *WallpaperPolicy {
	if p == nil || (p.Sessions <= 0 && p.RDPSessions <= 0) {
		return nil
	}
	return &WallpaperPolicy{
		Sessions:     max(0, min(p.Sessions, 1000)),
		RDPSessions:  max(0, min(p.RDPSessions, 1000)),
		Technician:   cleanWallpaperText(p.Technician),
		Organization: cleanWallpaperText(p.Organization),
		Site:         cleanWallpaperText(p.Site),
	}
}

func cleanWallpaperText(s string) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, s)
	if r := []rune(s); len(r) > MaxWallpaperText {
		s = string(r[:MaxWallpaperText])
	}
	return strings.TrimSpace(s)
}
