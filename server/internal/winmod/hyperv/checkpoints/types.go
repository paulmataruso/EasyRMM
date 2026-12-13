package checkpoints

// Checkpoint is one node of a VM's checkpoint tree. Type is the name of the SnapshotType enum in snake case (standard, recovery, planned,
// replica ...), never the localized text; ParentID is empty for a root.
type Checkpoint struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	ParentID string `json:"parentId"`
	Type     string `json:"type"`
	Created  string `json:"created"`
}

// List is what checkpoint_list answers: the VM's checkpoints (500 at most, oldest first), the one the VM is based on now ("Now") and the
// VM's checkpoint type (disabled, standard, production, production_only), which the dialogs name.
type List struct {
	VMID           string       `json:"vmId"`
	CheckpointType string       `json:"checkpointType"`
	Now            string       `json:"now"`
	Total          int          `json:"total"`
	Truncated      bool         `json:"truncated"`
	Items          []Checkpoint `json:"items"`
}

// StartResult is what checkpoint_create, checkpoint_delete and checkpoint_apply return, in the shape every operation-starting action
// answers (contract section 7.1). LowSpace is set by checkpoint_create when the checkpoint folder's volume is under the reserve: a warning.
type StartResult struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
	LowSpace       bool    `json:"lowSpace,omitempty"`
}
