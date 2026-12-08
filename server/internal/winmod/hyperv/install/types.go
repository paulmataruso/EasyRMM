package install

import (
	"encoding/json"
	"strings"
	"unicode"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// ProbeResult is what vm_agent_probe returns: what the host can read about the VM with no guest credential. The text fields come
// from the guest, so the script cuts them and strips control characters, and the server never decides by them beyond the hint.
// Contact says the integration services were in contact, which is the only time the intrinsic values mean anything.
type ProbeResult struct {
	OSHint            string   `json:"osHint"`
	GuestName         string   `json:"guestName,omitempty"`
	Addresses         []string `json:"addresses"`
	VerifiedAddresses []string `json:"verifiedAddresses"`
	HostPath          bool     `json:"hostPath"`
	VMState           string   `json:"vmState"`
	Contact           bool     `json:"contact"`
}

// maxGuestName and maxGuestAddresses bound what a guest's own report may put on the page.
const (
	maxGuestName      = 100
	maxGuestAddresses = 16
	maxGuestAddress   = 64
)

// guestText keeps a guest's text short and printable: control characters (line breaks too) and surrogates dropped, cut to n characters.
func guestText(s string, n int) string {
	var b strings.Builder
	count := 0
	for _, r := range s {
		if unicode.IsControl(r) || (r >= 0xD800 && r <= 0xDFFF) {
			continue
		}
		if count++; count > n {
			break
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(b.String())
}

// probeDecode reads the probe's data strictly and bounds every piece of guest text again: the script cuts and cleans it, but what the host
// reports is the guest's word, so the server does not rely on that when it stores the result for the console.
func probeDecode(data json.RawMessage) (json.RawMessage, error) {
	v, err := winmod.Typed[ProbeResult]()(data)
	if err != nil {
		return nil, err
	}
	var r ProbeResult
	if err := json.Unmarshal(v, &r); err != nil {
		return nil, err
	}
	r.GuestName = guestText(r.GuestName, maxGuestName)
	for _, list := range []*[]string{&r.Addresses, &r.VerifiedAddresses} {
		out := make([]string, 0, len(*list))
		for _, a := range *list {
			if a = guestText(a, maxGuestAddress); a != "" && len(out) < maxGuestAddresses {
				out = append(out, a)
			}
		}
		*list = out
	}
	return json.Marshal(r)
}

// PreflightResult is what vm_agent_preflight returns: green, or the step that is red, its refusal code and the address looked at.
// VMID and OS say which check this was, so the server can tie a green result to one VM.
type PreflightResult struct {
	OK      bool   `json:"ok"`
	Step    string `json:"step,omitempty"`
	Code    string `json:"code,omitempty"`
	Address string `json:"address,omitempty"`
	VMID    string `json:"vmId"`
	OS      string `json:"os"`
}

// StartResult is what vm_agent_install_start returns, in the shape every operation-starting action answers (contract section
// 7.1) with the install's ID.
type StartResult struct {
	OpID           string  `json:"opId"`
	InstallID      string  `json:"installId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
}

// StatusResult is the progress the host read from the guest's key-value data. Known is false when the guest wrote nothing for this
// install, or the integration services were not in contact (progress is then unknown, never "failed").
type StatusResult struct {
	Known   bool   `json:"known"`
	Step    string `json:"step,omitempty"`
	OK      bool   `json:"ok,omitempty"`
	Code    string `json:"code,omitempty"`
	VMState string `json:"vmState"`
}

// CleanupResult is what vm_agent_install_cleanup returns.
type CleanupResult struct {
	OK      bool `json:"ok"`
	Removed int  `json:"removed"`
}
