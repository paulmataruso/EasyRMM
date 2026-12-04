package scan

import (
	"encoding/json"
	"strings"
)

// Families of Linux distributions a profile can be for (the "family" of its platform).
const (
	FamilyDebian = "debian"
	FamilyRHEL   = "rhel"
)

var familyWords = map[string][]string{
	FamilyDebian: {"ubuntu", "debian", "mint", "raspbian", "kali", "pop!_os", "elementary"},
	FamilyRHEL:   {"red hat", "rhel", "rocky", "alma", "centos", "fedora", "oracle linux", "amazon linux"},
}

// Family names the family of a computer from its operating system description (the distribution's
// PRETTY_NAME, such as "Ubuntu 24.04.1 LTS"): FamilyDebian, FamilyRHEL, or "" when it cannot be told.
func Family(osDescription string) string {
	d := strings.ToLower(osDescription)
	for _, fam := range []string{FamilyDebian, FamilyRHEL} {
		for _, w := range familyWords[fam] {
			if strings.Contains(d, w) {
				return fam
			}
		}
	}
	return ""
}

// FamilyOf reads the "family" of a profile's platform JSON; "" means the profile is for every family.
func FamilyOf(platform []byte) string {
	var p struct {
		Family string `json:"family"`
	}
	_ = json.Unmarshal(platform, &p)
	return p.Family
}

// FamilyFits says whether a computer may be scanned with a profile of the family. A profile with no
// family fits everything; a computer whose family cannot be told is scanned, not refused on a guess;
// otherwise the two must match. Windows computers are not judged here.
func FamilyFits(profileFamily, platform, osDescription string) bool {
	if profileFamily == "" || platform != "linux" {
		return true
	}
	f := Family(osDescription)
	return f == "" || f == profileFamily
}
