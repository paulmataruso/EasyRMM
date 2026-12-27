package transfer

// Started is what an action that starts an operation answers (contract section 7.1): the operation's ID, its state and epoch. The job
// is the runner's to start, so jobId is null here; Tasks follows it.
type Started struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
}

// Checked is hyperv.import_check: what is in the folder, what Hyper-V says about registering it, and which adapters point at a switch
// this computer does not have. The planned virtual machine it made is already destroyed when this is answered.
type Checked struct {
	OpID       string           `json:"opId"`
	Name       string           `json:"name"`
	ID         string           `json:"id"`
	Generation int              `json:"generation"`
	Version    string           `json:"version"`
	Root       string           `json:"root"`
	Vmcx       string           `json:"vmcx"`
	IDInUse    bool             `json:"idInUse"`
	Disks      []CheckedDisk    `json:"disks"`
	Adapters   []CheckedNIC     `json:"adapters"`
	Problems   []CheckedProblem `json:"problems"`
}

// CheckedDisk is a disk or a removable image the configuration names. State is ok, repointed (the copy in the folder is used), ejected (a
// DVD or floppy image outside the folder is detached), or one of missing, outside, in_use, not_a_disk and passthrough, which refuse the import.
type CheckedDisk struct {
	Kind  string `json:"kind"`
	Name  string `json:"name"`
	Path  string `json:"path"`
	State string `json:"state"`
}

// CheckedNIC is a network adapter of the configuration. SwitchMissing says the switch it was connected to is not on this computer.
type CheckedNIC struct {
	Name          string `json:"name"`
	SwitchID      string `json:"switchId"`
	SwitchMissing bool   `json:"switchMissing"`
}

// CheckedProblem is one thing Hyper-V says would stop the import: its own message number and message, and where it is (adapter, disk or other).
type CheckedProblem struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Kind    string `json:"kind"`
}

// ShareChecked is hyperv.import_share_check: what the list of files of an export on a share says, and whether the files are there.
// Encryption is what the host's own SMB client says of the connection: encrypted, plain or unknown. Missing are the files (at most
// 20) that are not there or are not the size the list says.
type ShareChecked struct {
	Name       string   `json:"name"`
	ID         string   `json:"id"`
	Generation int      `json:"generation"`
	IDInUse    bool     `json:"idInUse"`
	Files      int      `json:"files"`
	TotalBytes int64    `json:"totalBytes"`
	Encryption string   `json:"encryption"`
	Missing    []string `json:"missing"`
}
