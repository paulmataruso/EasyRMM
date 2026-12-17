package transfer

// IsoList is hyperv.iso_list: the DVD images of a folder, and the downloads that are not finished in it. Sha256 is set only for an image that
// EasyRMM downloaded and checked, and only while the file is the one it checked (the same size and time); the list never reads a whole image.
type IsoList struct {
	Folder    string    `json:"folder"`
	Items     []IsoRow  `json:"items"`
	Fetching  []IsoPart `json:"fetching"`
	Truncated bool      `json:"truncated"`
}

// IsoRow is one image. MountedOn names every virtual machine whose drive, or whose checkpoint's drive, holds it, by the machine's own ID.
type IsoRow struct {
	Name       string     `json:"name"`
	Path       string     `json:"path"`
	SizeBytes  int64      `json:"sizeBytes"`
	ModifiedAt string     `json:"modifiedAt"`
	Sha256     *string    `json:"sha256"`
	FetchedAt  *string    `json:"fetchedAt"`
	Verified   bool       `json:"verified"`
	MountedOn  []IsoMount `json:"mountedOn"`
}

// IsoMount is a virtual machine that has an image in a drive.
type IsoMount struct {
	VMID   string `json:"vmId"`
	VMName string `json:"vmName"`
	Kind   string `json:"kind"`
}

// IsoPart is a download in progress for a path of the folder: its operation's ID and how far it is. The operation is followed in Tasks.
type IsoPart struct {
	OpID    string `json:"opId"`
	Path    string `json:"path"`
	State   string `json:"state"`
	Step    string `json:"step"`
	Percent int    `json:"percent"`
}

// IsoDeleted is hyperv.iso_delete.
type IsoDeleted struct {
	Done bool   `json:"done"`
	Path string `json:"path"`
	Old  string `json:"old"`
	New  string `json:"new"`
}
