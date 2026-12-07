package hyperv

import (
	"encoding/json"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
)

// Guest links (ADR-0099 section 7). A host's inventory and VM list say, for each virtual machine, its BIOS serial and the MACs
// of its adapters. A computer of the same organization that shows the same serial or a MAC is proposed as the VM's EasyRMM
// device. The server never links by itself (ADR-0066's rule): a person chooses Link, or Not this device, and the answer is kept.

// Link states.
const (
	LinkNone     = "none"
	LinkProposed = "proposed"
	LinkLinked   = "linked"
	LinkRefused  = "refused"
)

// Where a link came from.
const (
	BasisOperator               = "operator"
	BasisInstallUnconfirmed     = "install_token_unconfirmed"
	BasisInstallConfirmed       = "install_token_confirmed"
	seenRewrite                 = time.Hour
	seenPurge                   = 7 * 24 * time.Hour
	maxGuestsPerReport          = 5000
	actionInventory             = "hyperv.inventory"
	actionVMList                = "hyperv.vm_list"
	AuditGuestLink              = "hyperv.guest_link"
	AuditGuestUnlink            = "hyperv.guest_unlink"
	AuditGuestRefuse            = "hyperv.guest_refuse"
	evidenceSerial, evidenceMAC = "serial", "mac"
)

var (
	vmIDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	macPattern  = regexp.MustCompile(`^[0-9A-F]{12}$`)
	// serialPlaceholders are what firmware reports when nobody set a serial: matching them would link strangers.
	serialPlaceholders = []string{"NONE", "NA", "N/A", "0", "TOBEFILLEDBYO.E.M.", "DEFAULTSTRING", "SYSTEMSERIALNUMBER", "NOTSPECIFIED", "UNKNOWN", "123456789"}
)

// GuestVM is one virtual machine as a host reported it, normalised.
type GuestVM struct {
	ID        string
	Name      string
	State     string
	Serial    string
	GUID      string
	MACs      []string
	Clustered bool
}

// NormalizeMAC returns the MAC as 12 upper-case hexadecimal digits, or false for anything else (and for the all-zero MAC).
func NormalizeMAC(s string) (string, bool) {
	var b strings.Builder
	for _, r := range strings.ToUpper(s) {
		switch r {
		case ':', '-', '.', ' ':
		default:
			b.WriteRune(r)
		}
	}
	m := b.String()
	if !macPattern.MatchString(m) || m == "000000000000" {
		return "", false
	}
	return m, true
}

// NormalizeSerial returns the BIOS serial in upper case, or "" when it is empty or a firmware placeholder.
func NormalizeSerial(s string) string {
	s = strings.ToUpper(strings.TrimSpace(s))
	if s == "" || len(s) > 128 {
		return ""
	}
	if slices.Contains(serialPlaceholders, strings.ReplaceAll(s, " ", "")) || strings.Trim(s, "0-") == "" {
		return ""
	}
	return s
}

func normalizeMACs(in []string) []string {
	out := []string{}
	for _, m := range in {
		if n, ok := NormalizeMAC(m); ok && !slices.Contains(out, n) {
			out = append(out, n)
		}
	}
	slices.Sort(out)
	return out
}

// ParseGuestVMs reads the VMs out of a successful inventory or vm_list result. whole is true only for a complete inventory:
// only then does a VM missing from it mean the VM is gone. Anything unreadable is no VMs.
func ParseGuestVMs(action string, data []byte) (vms []GuestVM, whole bool) {
	type vm struct {
		ID        string   `json:"id"`
		Name      string   `json:"name"`
		State     string   `json:"state"`
		Clustered bool     `json:"clustered"`
		Serial    string   `json:"serial"`
		BIOS      string   `json:"biosSerial"`
		GUID      string   `json:"guid"`
		MACs      []string `json:"macs"`
	}
	var in struct {
		Truncated bool `json:"truncated"`
		VMs       []vm `json:"vms"`
		Items     []vm `json:"items"`
	}
	if (action != actionInventory && action != actionVMList) || json.Unmarshal(data, &in) != nil {
		return nil, false
	}
	list := in.VMs
	if action == actionVMList {
		list = in.Items
	}
	if len(list) > maxGuestsPerReport {
		list = list[:maxGuestsPerReport]
		in.Truncated = true
	}
	seen := map[string]bool{}
	for _, v := range list {
		id := strings.ToLower(strings.TrimSpace(v.ID))
		if !vmIDPattern.MatchString(id) || seen[id] {
			continue
		}
		seen[id] = true
		serial := v.Serial
		if serial == "" {
			serial = v.BIOS
		}
		vms = append(vms, GuestVM{ID: id, Name: clip(v.Name, 256), State: clip(v.State, 64), Serial: NormalizeSerial(serial),
			GUID: clip(strings.ToLower(strings.TrimSpace(v.GUID)), 64), MACs: normalizeMACs(v.MACs), Clustered: v.Clustered})
	}
	return vms, action == actionInventory && !in.Truncated
}

func clip(s string, n int) string {
	s = strings.TrimSpace(s)
	if len(s) > n {
		return strings.ToValidUTF8(s[:n], "")
	}
	return s
}

// Match is a computer of the host's organization with its serial and MACs.
type Match struct {
	Device uuid.UUID
	Serial string
	MACs   []string
}

// Evidence says what a computer shares with the VM: "serial", "mac", both, or nothing.
func (v GuestVM) Evidence(m Match) []string {
	var ev []string
	if v.Serial != "" && v.Serial == NormalizeSerial(m.Serial) {
		ev = append(ev, evidenceSerial)
	}
	for _, mac := range m.MACs {
		if n, ok := NormalizeMAC(mac); ok && slices.Contains(v.MACs, n) {
			ev = append(ev, evidenceMAC)
			break
		}
	}
	return ev
}

// guestRow is a row of hyperv_guests.
type guestRow struct {
	Host, Org, Site uuid.UUID
	VM              GuestVM
	Guest           *uuid.UUID
	State, Basis    string
	Candidates      []uuid.UUID
	Evidence        map[string][]string
	Refused         []uuid.UUID
	DecidedBy       *uuid.UUID
	DecidedAt       *time.Time
	SeenAt          time.Time
}

// resolve gives the row a VM's report makes. old is the row as stored, or nil. matches are the organization's computers that
// show the VM's serial or a MAC; taken are the computers already linked to another VM, which are not proposed again. A
// person's decision survives the report; a link does not survive the host moving to another organization, and the answer
// "Not this device" is kept for a computer for as long as the row lives.
func resolve(old *guestRow, host, org, site uuid.UUID, vm GuestVM, matches []Match, taken map[uuid.UUID]bool, now time.Time) guestRow {
	row := guestRow{Host: host, Org: org, Site: site, VM: vm, State: LinkNone, SeenAt: now, Evidence: map[string][]string{}}
	if old != nil {
		row.SeenAt = old.SeenAt
		if old.Org == org {
			row.Guest, row.Basis, row.DecidedBy, row.DecidedAt, row.Refused = old.Guest, old.Basis, old.DecidedBy, old.DecidedAt, old.Refused
			if old.State == LinkLinked && old.Guest != nil {
				row.State = LinkLinked
			}
		}
	}
	if row.State != LinkLinked {
		row.Guest, row.Basis = nil, ""
	}
	matched := 0
	for _, m := range matches {
		ev := vm.Evidence(m)
		if len(ev) == 0 || m.Device == host || taken[m.Device] && (row.Guest == nil || *row.Guest != m.Device) {
			continue
		}
		matched++
		if slices.Contains(row.Refused, m.Device) {
			continue
		}
		row.Candidates = append(row.Candidates, m.Device)
		row.Evidence[m.Device.String()] = ev
	}
	slices.SortFunc(row.Candidates, func(a, b uuid.UUID) int { return strings.Compare(a.String(), b.String()) })
	if row.State != LinkLinked {
		switch {
		case len(row.Candidates) > 0:
			row.State = LinkProposed
		case matched > 0:
			row.State = LinkRefused
		}
	}
	if row.Candidates == nil {
		row.Candidates = []uuid.UUID{}
	}
	if row.Refused == nil {
		row.Refused = []uuid.UUID{}
	}
	if old != nil && now.Sub(old.SeenAt) >= seenRewrite {
		row.SeenAt = now
	}
	return row
}

// same says the stored row already holds everything the report would write, so no write is needed. The time of the last
// sighting is rewritten only when it is an hour old (seenRewrite), and then the row is not the same.
func (r guestRow) same(o guestRow) bool {
	return r.Org == o.Org && r.Site == o.Site && r.State == o.State && r.Basis == o.Basis && r.VM.Name == o.VM.Name && r.VM.State == o.VM.State &&
		r.VM.Serial == o.VM.Serial && r.VM.GUID == o.VM.GUID && r.VM.Clustered == o.VM.Clustered && slices.Equal(r.VM.MACs, o.VM.MACs) &&
		slices.Equal(r.Candidates, o.Candidates) && slices.Equal(r.Refused, o.Refused) && ptrEqual(r.Guest, o.Guest) && r.SeenAt.Equal(o.SeenAt)
}

func ptrEqual(a, b *uuid.UUID) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}
