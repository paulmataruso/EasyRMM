package host

// SetResult is hyperv.host_set: what changed, as compact text before and after, and whether the host needs a restart before a
// change takes effect (a NUMA spanning change does: the service must restart, and every virtual machine must be off to start).
type SetResult struct {
	Done          bool    `json:"done"`
	Old           *string `json:"old,omitempty"`
	New           *string `json:"new,omitempty"`
	RestartNeeded bool    `json:"restartNeeded"`
}

// Restarted is hyperv.service_restart: the service's state before and after, as text.
type Restarted struct {
	Done bool    `json:"done"`
	Old  *string `json:"old,omitempty"`
	New  *string `json:"new,omitempty"`
}

// Offender is a virtual machine a kind of health problem names. Only the VM's id, name and state are carried.
type Offender struct {
	ID    string `json:"id"`
	Name  string `json:"name"`
	State string `json:"state"`
}

// Group is one kind of problem: how many virtual machines have it and the first 20 of them.
type Group struct {
	Count int        `json:"count"`
	VMs   []Offender `json:"vms"`
}

// OldCheckpoint is the oldest checkpoint of one type of one virtual machine. AgeSeconds is its age when the host read it.
type OldCheckpoint struct {
	VMID       string `json:"vmId"`
	VMName     string `json:"vmName"`
	Type       string `json:"type"`
	Created    string `json:"created"`
	AgeSeconds int64  `json:"ageSeconds"`
}

// Checkpoints are the oldest checkpoints, oldest first, cut at 20: a threshold's offenders are always a prefix of the list, so a
// full list means "at least this many".
type Checkpoints struct {
	Total int             `json:"total"`
	Items []OldCheckpoint `json:"items"`
}

// Health is hyperv.health (ADR-0099 sections 9 and 10). Every state is an enum's name in snake case, never a cmdlet's words.
// ReplicationApplies is false when no virtual machine replicates, so the replication alert does not apply there.
type Health struct {
	ServiceState       string      `json:"serviceState"`
	VMCount            int         `json:"vmCount"`
	Critical           Group       `json:"critical"`
	HeartbeatLost      Group       `json:"heartbeatLost"`
	ReplicationApplies bool        `json:"replicationApplies"`
	ReplicationBad     Group       `json:"replicationCritical"`
	AutoStartOff       Group       `json:"autoStartOff"`
	Checkpoints        Checkpoints `json:"checkpoints"`
	Truncated          bool        `json:"truncated"`
}
