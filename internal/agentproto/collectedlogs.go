package agentproto

import "time"

// Collected logs (ADR-0060, slice 2). The collector seals the events it read
// into compressed blocks in a spool; the agent sends the blocks, oldest first,
// in signed requests, and the server acknowledges the highest sequence it
// stored or knowingly refused. The agent then deletes what was acknowledged.
const (
	// PathCollectedLogs receives blocks. A server without it, or without a
	// log store, answers 404 or 503, and the agent tries again later.
	PathCollectedLogs = "/api/agent/v1/collected-logs"
	// MaxCollectedBlocks is how many blocks a request holds at most;
	// MaxCollectedBlock the largest compressed block; MaxCollectedBody the
	// largest request body the server reads (blocks travel as base64).
	MaxCollectedBlocks = 8
	MaxCollectedBlock  = 512 << 10
	MaxCollectedBody   = 8 << 20
	// CollectedEvery is how often the agent looks at its spool.
	CollectedEvery = time.Minute
)

// StreamPriority marks a block of the priority stream (ADR-0060, Batches).
const StreamPriority = "priority"

// CollectedBlock is one block as it travels: one batch's events of one source.
type CollectedBlock struct {
	// Seq numbers the device's blocks, rising; the server stores each once.
	Seq    int64     `json:"seq"`
	Source string    `json:"source"`
	Class  string    `json:"class"`
	Start  time.Time `json:"start"`
	End    time.Time `json:"end"`
	Count  int       `json:"count"`
	// Stream is StreamPriority for a priority source's block, or empty. A
	// device that sends it has two streams, each with a position of its own;
	// one that does not has one.
	Stream string `json:"stream,omitempty"`
	// Raw is the size of the events before compression.
	Raw   int    `json:"raw"`
	Codec string `json:"codec"`
	Data  []byte `json:"data"`
}

// Own-change kinds: what Configure logging says it changed, so that the audit
// policy changes it causes are told from someone else's (ADR-0060, Detections).
const (
	ChangeAuditPolicy = "audit_policy" // Windows: an audit subcategory was raised or put back
	ChangeAuditRules  = "audit_rules"  // Linux: auditd rules were loaded or removed
	// MaxCollectedChanges is how many changes a request holds at most.
	MaxCollectedChanges = 64
)

// CollectedChange is a change Configure logging made on the computer, at the
// time it made it. It carries no setting values.
type CollectedChange struct {
	Time   time.Time `json:"time"`
	Kind   string    `json:"kind"`
	Detail string    `json:"detail,omitempty"`
}

// CollectedBatch is what the agent sends to PathCollectedLogs: blocks, and
// the changes Configure logging made since the last request. A request with
// only changes is allowed.
type CollectedBatch struct {
	Blocks  []CollectedBlock  `json:"blocks"`
	Changes []CollectedChange `json:"changes,omitempty"`
	// Status is how collection and Configure logging stand on the computer
	// (ADR-0060, Status); a request with only a status is allowed.
	Status *CollectedStatus `json:"status,omitempty"`
}

// Bounds of a status, which the server also holds a report to.
const (
	MaxStatusItems  = 64
	MaxStatusDetail = 300
)

// File source states (CollectedStatus.File).
const (
	FileReading   = "reading"    // the journal keeps nothing and the authentication log's file is read
	FileNotNeeded = "not_needed" // the journal keeps the messages, so the file is not read twice
	FileMissing   = "missing"    // the journal keeps nothing and there is no file to read
)

// Configure modes (ConfigureStatus.Mode).
const (
	ConfigureConfigured = "configured"
	ConfigureUndone     = "undone"
)

// ConfigureItem is the outcome of one setting of Configure logging: in place,
// set, managed elsewhere (with the owner in Detail), check only, skipped,
// failed, put back or left.
type ConfigureItem struct {
	ID     string `json:"id"`
	Status string `json:"status"`
	Detail string `json:"detail,omitempty"`
}

// ConfigureStatus is the last run of Configure logging.
type ConfigureStatus struct {
	Mode  string          `json:"mode"`
	At    time.Time       `json:"at"`
	Items []ConfigureItem `json:"items"`
}

// FileSourceStatus is the state of the authentication log's file source
// (linux.file); Detail says why when it is not read.
type FileSourceStatus struct {
	State  string `json:"state"`
	Detail string `json:"detail,omitempty"`
}

// What CollectionStatus says.
const (
	// CollectionUnavailable: collection is on for the computer, but no
	// collector can run there (none for its system, or it failed to install).
	CollectionUnavailable = "unavailable"
)

// CollectionStatus says why collection that is switched on collects nothing
// on this computer; Detail is plain text for the console.
type CollectionStatus struct {
	State  string `json:"state"`
	Detail string `json:"detail,omitempty"`
}

// SourceStatus is one source as the collector sees it: its newest event, how
// late that was written (the delay) and how many events it has had since the
// collector started.
type SourceStatus struct {
	Source       string    `json:"source"`
	LastEvent    time.Time `json:"lastEvent"`
	DelaySeconds int       `json:"delaySeconds"`
	Events       int64     `json:"events"`
}

// ReaderStatus counts the passes in which a reader could not read: stretches
// the collector did not see, which it reads again from its position.
type ReaderStatus struct {
	Reader   string `json:"reader"`
	Failures int64  `json:"failures"`
}

// CollectedStatus is what the agent tells the server of logging on the
// computer, when something changes and at least hourly.
type CollectedStatus struct {
	Configure *ConfigureStatus  `json:"configure,omitempty"`
	File      *FileSourceStatus `json:"file,omitempty"`
	// Collection is set only where collection is on and cannot run.
	Collection *CollectionStatus `json:"collection,omitempty"`
	// Sources, Readers and Dropped are the collector's own account: delays,
	// reader failures (gaps) and blocks the spool dropped for want of room.
	Sources []SourceStatus `json:"sources,omitempty"`
	Readers []ReaderStatus `json:"readers,omitempty"`
	Dropped int64          `json:"dropped,omitempty"`
}

// CollectedAck answers a batch.
type CollectedAck struct {
	// Seq is the highest sequence the server has stored or refused for the
	// device; blocks up to it may be deleted.
	Seq int64 `json:"seq"`
	// PrioritySeq is the same for the priority stream. Streams is 2 when the
	// server keeps the two streams apart: an agent sends the streams apart
	// (priority first) only after a server has said so.
	PrioritySeq int64 `json:"prioritySeq,omitempty"`
	Streams     int   `json:"streams,omitempty"`
	// Refused counts the blocks of the request the server did not store
	// (over the device's daily quota, or malformed).
	Refused int `json:"refused,omitempty"`
}
