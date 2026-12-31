package ops

import "encoding/json"

// Status is hyperv.op_status (contract section 2.2). Entries and tombstones are the journal's own JSON (contract sections 1.2 and 1.5),
// kept as it is so the server reads every field, including ones a later journal version adds.
type Status struct {
	SchemaVersion int               `json:"schemaVersion"`
	GeneratedAt   string            `json:"generatedAt"`
	HostName      string            `json:"hostName"`
	BootTime      string            `json:"bootTime"`
	Runner        Runner            `json:"runner"`
	Entries       []json.RawMessage `json:"entries"`
	Tombstones    []json.RawMessage `json:"tombstones"`
	Holds         []Hold            `json:"holds"`
	Truncated     Truncated         `json:"truncated"`
	// Missing are the IDs asked for that have no entry and no tombstone on the host. It is never cut.
	Missing []string `json:"missing"`
}

// Runner is what the runner looks like on the host; Reason is null or not_armed, folder_acl, files_changed, task_disabled, all_signed or runner_dead.
type Runner struct {
	Armed          bool    `json:"armed"`
	FolderOK       bool    `json:"folderOk"`
	TaskPresent    bool    `json:"taskPresent"`
	TaskEnabled    bool    `json:"taskEnabled"`
	FilesOK        bool    `json:"filesOk"`
	Running        bool    `json:"running"`
	PID            *int    `json:"pid"`
	HvrunSha       *string `json:"hvrunSha"`
	JournalVersion int     `json:"journalVersion"`
	Reason         *string `json:"reason"`
}

// Hold is a host hold (contract section 3), with whether it is live by the host's clock and whether its journal entry exists.
type Hold struct {
	OpID                string `json:"opId"`
	StartedAt           string `json:"startedAt"`
	LastProgressAt      string `json:"lastProgressAt"`
	StalledLimitSeconds int    `json:"stalledLimitSeconds"`
	CeilingSeconds      int    `json:"ceilingSeconds"`
	Kind                string `json:"kind"`
	VM                  string `json:"vm"`
	Live                bool   `json:"live"`
	HasEntry            bool   `json:"hasEntry"`
}

// Truncated counts what op_status left out to stay under the result limit.
type Truncated struct {
	Entries    int `json:"entries"`
	Tombstones int `json:"tombstones"`
}

// Repaired is runner_repair's result.
type Repaired struct {
	Armed     bool    `json:"armed"`
	FolderOK  bool    `json:"folderOk"`
	FilesOK   bool    `json:"filesOk"`
	TaskThere bool    `json:"taskPresent"`
	Triggered bool    `json:"triggered"`
	HvrunSha  *string `json:"hvrunSha"`
}

// Canceled is job_cancel's result: outcome is canceled (JobState 8 seen), finished_first (JobState 7 seen) or pending.
type Canceled struct {
	JobID     string `json:"jobId"`
	Outcome   string `json:"outcome"`
	JobState  int    `json:"jobState"`
	ErrorCode int    `json:"errorCode"`
}

// Resumed is op_resume's result.
type Resumed struct {
	OpID  string `json:"opId"`
	Epoch int    `json:"epoch"`
	State string `json:"state"`
	Step  string `json:"step"`
}

// RolledBack is op_rollback's result.
type RolledBack struct {
	OpID      string `json:"opId"`
	Epoch     int    `json:"epoch"`
	State     string `json:"state"`
	Direction string `json:"direction"`
}

// Closed is op_close's result.
type Closed struct {
	OpID        string `json:"opId"`
	Epoch       int    `json:"epoch"`
	State       string `json:"state"`
	Entry       string `json:"entry"`
	HoldDeleted bool   `json:"holdDeleted"`
}

// PairEnded is op_pair_end's result: Entry is "released" (the await step failed with pair_ended and the entry ended failed) or "ended"
// (the entry had ended already; State is its real state).
type PairEnded struct {
	OpID        string `json:"opId"`
	Epoch       int    `json:"epoch"`
	State       string `json:"state"`
	Entry       string `json:"entry"`
	HoldDeleted bool   `json:"holdDeleted"`
}

// Released is hold_release's result.
type Released struct {
	OpID     string `json:"opId"`
	Released bool   `json:"released"`
}

// Leftover is one candidate of leftovers_list; Refusal is null or the code that makes it not deletable.
type Leftover struct {
	OpID        string  `json:"opId"`
	OutputIndex int     `json:"outputIndex"`
	Kind        string  `json:"kind"`
	Path        string  `json:"path"`
	SizeBytes   int64   `json:"sizeBytes"`
	Reason      string  `json:"reason"`
	Deletable   bool    `json:"deletable"`
	Refusal     *string `json:"refusal"`
	// Also are the other operations that left the same path: a delete names them all, so it settles them all.
	Also []LeftoverRef `json:"also,omitempty"`
}

// LeftoverRef is one output of one operation.
type LeftoverRef struct {
	OpID        string `json:"opId"`
	OutputIndex int    `json:"outputIndex"`
}

// LeftoverList is leftovers_list's result (at most 200 items).
type LeftoverList struct {
	Leftovers []Leftover `json:"leftovers"`
	Truncated bool       `json:"truncated"`
}

// LeftoverDone is an item that leftovers_delete deleted.
type LeftoverDone struct {
	OpID        string `json:"opId"`
	OutputIndex int    `json:"outputIndex"`
	Path        string `json:"path"`
}

// LeftoverKept is an item it kept, with the code of the reason.
type LeftoverKept struct {
	OpID        string `json:"opId"`
	OutputIndex int    `json:"outputIndex"`
	Path        string `json:"path"`
	Reason      string `json:"reason"`
}

// LeftoversDeleted is leftovers_delete's result.
type LeftoversDeleted struct {
	Deleted []LeftoverDone `json:"deleted"`
	Kept    []LeftoverKept `json:"kept"`
}
