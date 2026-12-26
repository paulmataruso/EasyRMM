package agentproto

import (
	"fmt"
	"regexp"
	"strings"
	"time"
)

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
	// Serial and Model are the device's from its inventory, for a designed
	// wallpaper's fields.
	Serial string `json:"serial,omitempty"`
	Model  string `json:"model,omitempty"`
	// Design is the organization's wallpaper design (ADR-0142); absent for
	// the built-in picture.
	Design *WallpaperDesignRef `json:"design,omitempty"`
}

// WallpaperDesignRef names a design and the SHA-256 of its document, which
// in turn names its pictures by their SHA-256.
type WallpaperDesignRef struct {
	ID   string `json:"id"`
	Hash string `json:"hash"`
}

// PathWallpaperDesign is where an agent reads its organization's design.
func PathWallpaperDesign(id string) string { return "/api/agent/v1/wallpaper/designs/" + id }

// PathWallpaperAsset is where an agent reads one picture of that design.
func PathWallpaperAsset(sha string) string { return "/api/agent/v1/wallpaper/assets/" + sha }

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
		Serial:       cleanWallpaperText(p.Serial),
		Model:        cleanWallpaperText(p.Model),
		Design:       p.Design.clean(),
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

// clean drops a reference that is not an id and a SHA-256: both become parts
// of a request path and a file name.
func (r *WallpaperDesignRef) clean() *WallpaperDesignRef {
	if r == nil || !wallpaperIDRE.MatchString(r.ID) || !wallpaperHashRE.MatchString(r.Hash) {
		return nil
	}
	return &WallpaperDesignRef{ID: r.ID, Hash: r.Hash}
}

var (
	wallpaperIDRE   = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	wallpaperHashRE = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// FormatUptime writes a duration as "3 d 4 h" or "12 min"; empty for none.
func FormatUptime(d time.Duration) string {
	if d <= 0 {
		return ""
	}
	days, hours, mins := int(d.Hours())/24, int(d.Hours())%24, int(d.Minutes())%60
	switch {
	case days > 0:
		return fmt.Sprintf("%d d %d h", days, hours)
	case hours > 0:
		return fmt.Sprintf("%d h %d min", hours, mins)
	}
	return fmt.Sprintf("%d min", mins)
}
