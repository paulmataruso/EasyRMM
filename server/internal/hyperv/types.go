// Package hyperv is the server's half of the Hyper-V module's failure safety (ADR-0099 section 14, and the contract in
// docs/notes/hyperv-safety-contract.md): the record of every operation, the gate that checks and records one in the
// job's transaction, the watcher that settles records from the host's journal, the reboot hold, the alert, and the
// check that stops a retire or an organization move while an operation is open.
//
// The rules it keeps:
//   - The server settles a record only from the journal (op_status) and the job read by ID. A timer never cancels
//     anything, and a Wait expiry only drops a run that was never delivered.
//   - A delivered run that left no journal entry is unknown, never not_started.
//   - The same opId never makes a second job.
//   - Time from one clock is never compared with time from another.
package hyperv

import (
	"encoding/json"
	"time"

	"github.com/google/uuid"
)

// Record states (contract section 6.5).
const (
	StateRecorded    = "recorded"
	StateSent        = "sent"
	StateRunning     = "running"
	StateSucceeded   = "succeeded"
	StateFailed      = "failed"
	StateCanceled    = "canceled"
	StateInterrupted = "interrupted"
	StateRolledBack  = "rolled_back"
	StateAdopted     = "adopted"
	StateNotStarted  = "not_started"
	StateUnknown     = "unknown"
	StateAbandoned   = "abandoned"
)

// IsOpen says a record in this state is open: it holds the computer and locks its VM.
func IsOpen(state string) bool {
	switch state {
	case StateRecorded, StateSent, StateRunning, StateInterrupted, StateAdopted, StateUnknown:
		return true
	}
	return false
}

// isTerminalEntry says a host journal entry state is an end state.
func isTerminalEntry(state string) bool {
	switch state {
	case StateSucceeded, StateFailed, StateCanceled, StateRolledBack, StateAbandoned:
		return true
	}
	return false
}

// Limits and defaults.
const (
	// DefaultHoldHours is the organization's hypervRebootHoldHours when it has not set one.
	DefaultHoldHours = 8
	MinHoldHours     = 1
	MaxHoldHours     = 48
	// HoldCeiling is the hard ceiling of a hold, from its start.
	HoldCeiling = 7 * 24 * time.Hour
	// ProgressWindow is how long ago progress counts as "progressing" (op_close is not allowed on one that is).
	ProgressWindow = 30 * time.Minute
	// ExpiringWarning is how long before a stalled hold lapses the alert hyperv_hold_expiring opens.
	ExpiringWarning = time.Hour
	// UnreadAfter is how long a host may go unread before its open records are unknown.
	UnreadAfter = 6 * time.Hour
	// WatchEvery is how often the watcher reads a host that has an open record.
	WatchEvery = 60 * time.Second
	// PeerInventoryMaxAge is how old a Hyper-V host's inventory may be for the server to send _registeredVmIds.
	PeerInventoryMaxAge = 24 * time.Hour
	// OnlineWithin is how recently an agent must have been heard for a host to count as online for an operation.
	OnlineWithin = 2 * time.Minute
	// RestartRecently is how long a restart that succeeded still counts as counting down.
	RestartRecently = 10 * time.Minute
)

// MinAgentVersion is the oldest agent that carries the host half of the failure safety. A variable so that a test and
// the release process can set it.
var MinAgentVersion = "1.0.0-rc.21"

// Alert kinds (contract section 5.3).
const (
	AlertInterrupted = "hyperv_operation_interrupted"
	AlertExpiring    = "hyperv_hold_expiring"
	AlertLong        = "hyperv_hold_long"
)

// Record is one operation, as the API serves it.
type Record struct {
	ID              uuid.UUID       `json:"id"`
	OrganizationID  uuid.UUID       `json:"organizationId"`
	SiteID          uuid.UUID       `json:"siteId"`
	DeviceID        uuid.UUID       `json:"deviceId"`
	DeviceName      string          `json:"deviceName"`
	PeerDeviceIDs   []uuid.UUID     `json:"peerDeviceIds"`
	Kind            string          `json:"kind"`
	Action          string          `json:"action"`
	VMID            *string         `json:"vmId"`
	VMName          *string         `json:"vmName"`
	HostName        string          `json:"hostName"`
	Parts           []string        `json:"parts"`
	Steps           json.RawMessage `json:"steps"`
	Outputs         json.RawMessage `json:"outputs"`
	SafeState       json.RawMessage `json:"safeState"`
	Percent         int             `json:"percent"`
	State           string          `json:"state"`
	Open            bool            `json:"open"`
	Epoch           int             `json:"epoch"`
	Hold            bool            `json:"hold"`
	HoldStartedAt   time.Time       `json:"holdStartedAt"`
	LastProgressAt  time.Time       `json:"lastProgressAt"`
	HoldReleasedBy  *string         `json:"holdReleasedBy"`
	CreatedBy       *uuid.UUID      `json:"createdBy"`
	CreatedByLabel  string          `json:"createdByLabel"`
	CreatedAt       time.Time       `json:"createdAt"`
	JobID           *uuid.UUID      `json:"jobId"`
	RunID           *uuid.UUID      `json:"runId"`
	WinmodJobIDs    []string        `json:"winmodJobIds"`
	LastObservedAt  *time.Time      `json:"lastObservedAt"`
	SettledAt       *time.Time      `json:"settledAt"`
	Adopted         bool            `json:"adopted"`
	ClosePending    bool            `json:"closePending"`
	Detail          json.RawMessage `json:"detail"`
	StalledSeconds  int             `json:"holdStalledSeconds"`
	CeilingSeconds  int             `json:"holdCeilingSeconds"`
	HoldExpiringAt  *time.Time      `json:"-"`
	HoldLongAt      *time.Time      `json:"-"`
	Revision        int             `json:"-"`
	ProgressHash    string          `json:"-"`
	Reread          bool            `json:"-"`
	Reserved        json.RawMessage `json:"-"`
	CloseEpoch      *int            `json:"-"`
	LastProgressSrv time.Time       `json:"-"`
}

// ---- op_status result (contract section 2.2), as far as the server reads it ----

// Status is the result of op_status.
type Status struct {
	SchemaVersion int             `json:"schemaVersion"`
	GeneratedAt   string          `json:"generatedAt"`
	HostName      string          `json:"hostName"`
	BootTime      string          `json:"bootTime"`
	Runner        json.RawMessage `json:"runner"`
	Entries       []Entry         `json:"entries"`
	Tombstones    []Tombstone     `json:"tombstones"`
	Holds         []HostHold      `json:"holds"`
	Truncated     struct {
		Entries    int `json:"entries"`
		Tombstones int `json:"tombstones"`
	} `json:"truncated"`
}

// Entry is a journal entry (contract section 1.2), as far as the server reads it.
type Entry struct {
	OpID      string          `json:"opId"`
	Kind      string          `json:"kind"`
	Action    string          `json:"action"`
	VMID      *string         `json:"vmId"`
	VMName    *string         `json:"vmName"`
	HostName  string          `json:"hostName"`
	Parts     []string        `json:"parts"`
	State     string          `json:"state"`
	Direction string          `json:"direction"`
	SafeState json.RawMessage `json:"safeState"`
	Epoch     int             `json:"epoch"`
	Revision  int             `json:"revision"`
	Percent   int             `json:"percent"`
	Detail    string          `json:"detail"`
	StepCount int             `json:"stepCount"`
	Steps     json.RawMessage `json:"steps"`
	Outputs   json.RawMessage `json:"outputs"`
	Error     json.RawMessage `json:"error"`
}

// Tombstone is what the host keeps of an old entry.
type Tombstone struct {
	OpID  string `json:"opId"`
	Kind  string `json:"kind"`
	State string `json:"state"`
	Epoch int    `json:"epoch"`
}

// HostHold is a hold on the host, as op_status lists it.
type HostHold struct {
	OpID     string `json:"opId"`
	Live     bool   `json:"live"`
	HasEntry bool   `json:"hasEntry"`
}

// entryStep is the part of a journal step the server reads.
type entryStep struct {
	Name     string          `json:"name"`
	State    string          `json:"state"`
	JobID    *string         `json:"jobId"`
	Percent  int             `json:"percent"`
	Progress json.RawMessage `json:"progress"`
}

// startResult is the start result of an operation action (contract section 7.1).
type startResult struct {
	OpID  string  `json:"opId"`
	JobID *string `json:"jobId"`
	State string  `json:"state"`
	Epoch int     `json:"epoch"`
}

// controlResult is what op_resume, op_rollback and op_close answer (contract sections 7.5 to 7.7).
type controlResult struct {
	OpID  string `json:"opId"`
	Epoch int    `json:"epoch"`
	State string `json:"state"`
}
