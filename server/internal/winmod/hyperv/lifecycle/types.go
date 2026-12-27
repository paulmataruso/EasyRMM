package lifecycle

// KeptFile is a disk file the delete left in place, and why: shared (another VM or checkpoint uses it), not_a_disk,
// path_refused, missing or failed.
type KeptFile struct {
	Path   string `json:"path"`
	Reason string `json:"reason"`
}

// Deleted is what vm_delete did: the files it deleted and the ones it kept, each list cut at 200 rows (Truncated says so).
type Deleted struct {
	Done          bool       `json:"done"`
	OpID          string     `json:"opId"`
	Deleted       []string   `json:"deleted"`
	Kept          []KeptFile `json:"kept"`
	FolderRemoved bool       `json:"folderRemoved"`
	Truncated     bool       `json:"truncated"`
}

// OldCopyRemoved is what vm_remove_old_copy did: whether it removed the copy's replication first, and the disk files it kept, which Leftovers
// now lists (cut at 200 rows; Truncated says so).
type OldCopyRemoved struct {
	Done               bool     `json:"done"`
	OpID               string   `json:"opId"`
	ReplicationRemoved bool     `json:"replicationRemoved"`
	Kept               []string `json:"kept"`
	Truncated          bool     `json:"truncated"`
}
