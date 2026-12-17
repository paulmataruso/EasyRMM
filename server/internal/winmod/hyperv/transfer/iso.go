package transfer

import (
	"net/netip"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

// The download rules of iso_fetch (ADR-0117, WP-I). The server refuses what it can see in the address itself, before an operation exists;
// the script on the computer applies the same rules again and adds what only the computer can know: where the name resolves, the answer of
// each hop of a redirect, and the size the server announces. The numbers below are in the script's Get-IsoLimits too; a test compares them.
const (
	// MaxIsoBytes is the most a download may be: 16 GiB. A larger announced size is refused before any byte is fetched, and a job that
	// turns out larger is never finished.
	MaxIsoBytes = int64(16) << 30
	// MaxIsoRedirects is how many redirects the script follows when it reads the address (each hop is checked as a new address).
	MaxIsoRedirects = 3
	// MaxIsoURL is the longest address.
	MaxIsoURL = 2048
	// IsoKind is the operation kind of a download.
	IsoKind = "iso_fetch"
)

var (
	sha256Hex = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
	// isoName is a file name: letters, digits, space, dot, dash, underscore and parentheses; it ends in .iso and not in a ".part.iso".
	isoName = regexp.MustCompile(`(?i)^[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,95}\.iso$`)
	// A host name is never one of these, whatever it resolves to: the computer's own name for itself and the names an organization keeps inside.
	internalSuffixes = []string{".localhost", ".local", ".localdomain", ".internal", ".intranet", ".lan", ".home", ".corp", ".private", ".home.arpa", ".test", ".invalid", ".example"}
)

// CheckIsoURL refuses an address that is not an https address of a host named in DNS: no other scheme, no user name or password, no
// other port than 443, no address written as a number, and no name that is only valid inside a network. The script resolves the name on
// the computer and refuses a private result (the SSRF guard); this is the part of it the server can do without a network.
func CheckIsoURL(s string) string {
	if len(s) > MaxIsoURL {
		return "The address is too long."
	}
	u, err := url.Parse(s)
	switch {
	case err != nil || u.Host == "":
		return "This is not an address."
	case !strings.EqualFold(u.Scheme, "https"):
		return "Only https addresses are allowed."
	case u.User != nil:
		return "The address must not carry a user name or a password."
	case u.Port() != "" && u.Port() != "443":
		return "Only the standard https port (443) is allowed."
	case strings.ContainsAny(s, " \t\r\n\\"):
		return "The address holds a character that is not allowed."
	}
	host := strings.ToLower(strings.TrimSuffix(u.Hostname(), "."))
	if _, err := netip.ParseAddr(strings.Trim(host, "[]")); err == nil || strings.HasPrefix(u.Host, "[") {
		return "Give the address with a name, not a number."
	}
	switch {
	case isNumericHost(host):
		return "Give the address with a name, not a number."
	case !strings.Contains(host, "."):
		return "The address must name a host on the internet."
	case host == "localhost":
		return "The address must name a host on the internet."
	}
	for _, suf := range internalSuffixes {
		if strings.HasSuffix(host, suf) {
			return "The address names a host inside a network, not on the internet."
		}
	}
	return ""
}

// isNumericHost says a name is made only of the forms a resolver reads as the parts of an IPv4 address: decimal (2130706433, 127.1) or 0x-prefixed hex
// (0x7f.1). Octal needs no case of its own: it is made of digits. A name with a letter in a label (cafe.be) is a name.
func isNumericHost(host string) bool {
	if host == "" {
		return false
	}
	for _, label := range strings.Split(host, ".") {
		if !numericLabel.MatchString(label) {
			return false
		}
	}
	return true
}

var numericLabel = regexp.MustCompile(`^([0-9]+|0[xX][0-9a-fA-F]*)$`)

// CheckIsoName is the file name an image is saved under: a plain name ending in .iso, never a ".part.iso" (that is the name of a download not finished).
func CheckIsoName(s string) string {
	switch {
	case !isoName.MatchString(s):
		return "Use a plain file name ending in .iso (letters, digits, spaces and . _ - ( ) + only)."
	case strings.HasSuffix(strings.ToLower(s), ".part.iso"):
		return "A name ending in .part.iso is the name of a download that is not finished."
	case strings.Contains(s, ".."), strings.HasSuffix(strings.TrimSuffix(strings.ToLower(s), ".iso"), " "):
		return "The name must not contain .. or end with a space."
	}
	return ""
}

// checkIsoPath: a path of an image ends in .iso (the file name rules are the script's, as for every disk file).
func checkIsoPath(s string) string {
	if !strings.HasSuffix(strings.ToLower(s), ".iso") {
		return "A DVD image is a file that ends in .iso."
	}
	if strings.HasSuffix(strings.ToLower(s), ".part.iso") {
		return "That is a download that is not finished."
	}
	return ""
}

// IsoPublicAddress says whether an address is one a download may come from: a global unicast address. Loopback, private, link-local, carrier-grade
// NAT, documentation, benchmarking, multicast, reserved, translation and tunnelling ranges are not. The script's Get-IsoAddressReason is the
// same table; both are tested on the same addresses.
func IsoPublicAddress(a netip.Addr) bool {
	a = a.Unmap()
	if !a.IsValid() || !a.IsGlobalUnicast() || a.IsPrivate() || a.IsLoopback() || a.IsLinkLocalUnicast() || a.IsMulticast() || a.IsUnspecified() {
		return false
	}
	for _, p := range nonPublic {
		if p.Contains(a) {
			return false
		}
	}
	return true
}

var nonPublic = func() []netip.Prefix {
	var out []netip.Prefix
	for _, s := range []string{
		"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4",
		"64:ff9b::/96", "100::/64", "2001::/32", "2001:db8::/32", "2002::/16", "3fff::/20", "fc00::/7", "fe80::/10", "fec0::/10",
	} {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}()

// checkFetch is the cross-field check of iso_fetch: the address, the name inside the path.
func checkFetch(p map[string]any) error {
	path, _ := p["path"].(string)
	if why := checkIsoPath(path); why != "" {
		return apperr.Invalid("params.path", why)
	}
	name := path[strings.LastIndex(path, `\`)+1:]
	if why := CheckIsoName(name); why != "" {
		return apperr.Invalid("params.path", why)
	}
	return nil
}

func isoURL() winmod.Param {
	// Sensitive: the address may carry a token in its path or query. The audit row records only its length and SHA-256 (validate.go); the value itself still
	// goes to the computer in the clear, which the download needs. The script never prints it.
	return winmod.Param{Name: "url", Type: winmod.Text, Required: true, Min: 12, Max: MaxIsoURL, Check: CheckIsoURL, Sensitive: true}
}

func isoSHA() winmod.Param {
	return winmod.Param{Name: "sha256", Type: winmod.Text, Required: true, Min: 64, Max: 64, Pattern: sha256Hex}
}

func isoPath() winmod.Param { return hvlib.Path("path", true) }

func isoPathFile() winmod.Param {
	p := hvlib.Path("path", true)
	p.Check = func(s string) string {
		if why := hvlib.CheckPath(s); why != "" {
			return why
		}
		return checkIsoPath(s)
	}
	return p
}

func driveParams() []winmod.Param {
	return []winmod.Param{
		{Name: "number", Type: winmod.Int, Min: 0, Max: 3},
		{Name: "location", Type: winmod.Int, Min: 0, Max: 63},
	}
}

// isoActions are the five actions of the image library (ADR-0117, WP-I). Only the download is an operation.
//
//	iso_list    read, hyperv.view
//	iso_fetch   tier 2, hyperv.manage, operation "iso_fetch": BITS download to a partial file, SHA-256 checked, then renamed
//	iso_attach  tier 2, hyperv.manage, the virtual machine's name typed: not while the image is in another machine, a move is open or the image is being fetched
//	iso_eject   tier 2, hyperv.manage, the virtual machine's name typed
//	iso_delete  tier 2, hyperv.manage, the file's path typed: not while any virtual machine or checkpoint has the image
func isoActions() []winmod.Action {
	manage, view := rbac.PermHyperVManage, rbac.PermHyperVView
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}

	list := hvlib.Read(src, "iso_list", "List the DVD images of a folder", 60, view, hvlib.Path("path", true))
	list.Decode, list.Freshness, list.CountField = winmod.Typed[IsoList](), time.Minute, "items"

	fetch := hvlib.Tier2(src, "iso_fetch", "Download a DVD image to the host", 120, manage, "path", isoURL(), isoSHA(), isoPath(), sizeMb(), hvlib.OpID(true))
	fetch.Operation, fetch.Check, fetch.Reserve = IsoKind, checkFetch, reserveOf
	fetch.Decode, fetch.AuditFromResult = winmod.Typed[Started](), []string{"opId", "state"}
	fetch.Invalidates = []string{"hyperv.iso_list", "hyperv.tasks"}

	attach := hvlib.Tier2(src, "iso_attach", "Put a DVD image in a virtual machine's drive", 120, manage, "vmName",
		append(append(append([]winmod.Param{}, vm...), isoPathFile()), driveParams()...)...)
	attach.Decode, attach.Guard = winmod.Typed[hvlib.Changed](), hvlib.GuardNotClustered
	attach.Invalidates = []string{"hyperv.iso_list", "hyperv.vm_get", "hyperv.vm_list", "hyperv.tasks"}

	eject := hvlib.Tier2(src, "iso_eject", "Take the DVD image out of a virtual machine's drive", 120, manage, "vmName",
		append(append([]winmod.Param{}, vm...), driveParams()...)...)
	eject.Decode, eject.Guard = winmod.Typed[hvlib.Changed](), hvlib.GuardNotClustered
	eject.Invalidates = attach.Invalidates

	del := hvlib.Tier2(src, "iso_delete", "Delete a DVD image from the host", 60, manage, "path", isoPathFile())
	del.Decode, del.Registered = winmod.Typed[IsoDeleted](), true
	del.Invalidates = []string{"hyperv.iso_list", "hyperv.vhd_list", "hyperv.tasks"}

	for _, a := range []*winmod.Action{&fetch, &attach, &eject, &del} {
		a.Wait = hvlib.WaitChange
		if a.Name != "hyperv.iso_fetch" {
			a.AuditFromResult = []string{"old", "new"}
		}
	}
	return []winmod.Action{list, fetch, attach, eject, del}
}
