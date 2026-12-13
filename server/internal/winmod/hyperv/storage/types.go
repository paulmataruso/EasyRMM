package storage

// DiskUser is who uses a disk file: a VM (the disk is attached), a checkpoint, a DVD drive (an ISO), "parent" (an ancestor in the chain of
// an attached disk) or "child" (the parent of an unattached differencing disk found in a scanned folder; Name is that disk).
type DiskUser struct {
	Kind string `json:"kind"`
	ID   string `json:"id"`
	Name string `json:"name"`
}

// Disk is one file of vhd_list: a .vhd, .vhdx, .avhdx or .iso. Unused says no VM, checkpoint, DVD drive or chain reaches it.
type Disk struct {
	ID               string     `json:"id"`
	Name             string     `json:"name"`
	Path             string     `json:"path"`
	Kind             string     `json:"kind"`
	Modified         *string    `json:"modified"`
	FileSizeBytes    int64      `json:"fileSizeBytes"`
	Format           string     `json:"format"`
	Type             string     `json:"type"`
	SizeBytes        int64      `json:"sizeBytes"`
	MinimumSizeBytes *int64     `json:"minimumSizeBytes"`
	ParentPath       string     `json:"parentPath"`
	Attached         bool       `json:"attached"`
	Readable         bool       `json:"readable"`
	Users            []DiskUser `json:"users"`
	Unused           bool       `json:"unused"`
}

// DiskList is a folder's disks, at most 200. ScanTruncated says the search for differencing children stopped at its limit.
type DiskList struct {
	Path          string `json:"path"`
	Parent        string `json:"parent"`
	Items         []Disk `json:"items"`
	Truncated     bool   `json:"truncated"`
	ScanTruncated bool   `json:"scanTruncated"`
}

// ChainLink is one disk of a differencing chain, from the disk up to its root.
type ChainLink struct {
	Path          string `json:"path"`
	Type          string `json:"type"`
	SizeBytes     int64  `json:"sizeBytes"`
	FileSizeBytes int64  `json:"fileSizeBytes"`
	Exists        bool   `json:"exists"`
}

// DiskDetail is vhd_get: the disk, whether Test-VHD calls it valid (null when it cannot be asked, as for a disk a running VM has open), and its chain.
type DiskDetail struct {
	Disk
	Valid *bool       `json:"valid"`
	Chain []ChainLink `json:"chain"`
}

// Started is the start result of an operation action (contract section 7.1) with the audit's old and new values.
type Started struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
	Old            *string `json:"old,omitempty"`
	New            *string `json:"new,omitempty"`
}

// Deleted is what vhd_delete did.
type Deleted struct {
	Done bool    `json:"done"`
	Path string  `json:"path"`
	Old  *string `json:"old,omitempty"`
	New  *string `json:"new,omitempty"`
}
