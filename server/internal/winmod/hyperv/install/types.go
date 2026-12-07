package install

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
	SSHBanner         string   `json:"sshBanner,omitempty"`
	SSHHostKey        string   `json:"sshHostKey,omitempty"`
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
