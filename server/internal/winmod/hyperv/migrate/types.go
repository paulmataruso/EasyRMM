package migrate

import (
	"regexp"
	"strings"
)

// Started is what the receive and the send answer (contract section 7.1): the operation's ID, its state and epoch. The runner does the
// work; Tasks follows it.
type Started struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
}

// Disk is one disk file of the VM and its size on disk.
type Disk struct {
	Path      string `json:"path"`
	SizeBytes int64  `json:"sizeBytes"`
}

// Adapter is one network adapter of the VM: Hyper-V connects it on the other host to the switch of SwitchName.
type Adapter struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	SwitchName string `json:"switchName"`
	Connected  bool   `json:"connected"`
}

// HostState is this host's migration settings as far as a move needs them.
type HostState struct {
	Enabled        bool   `json:"enabled"`
	Authentication string `json:"authentication"`
	Performance    string `json:"performance"`
}

// Problem is one reason the move cannot start, as one of EasyRMM's refusal codes; IDs are Hyper-V's message numbers when Hyper-V said it.
type Problem struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	IDs     []int  `json:"ids"`
}

// HyperVCheck is Hyper-V's own check (CheckVirtualSystemIsMigratable): its return value, the job's end and the errors it listed.
type HyperVCheck struct {
	Ran         bool         `json:"ran"`
	ReturnValue int          `json:"returnValue"`
	JobState    int          `json:"jobState"`
	ErrorCode   int          `json:"errorCode"`
	Seconds     int          `json:"seconds"`
	Errors      []HyperVItem `json:"errors"`
}

// HyperVItem is one error of a Hyper-V job: its message number and text (shown, never decided on).
type HyperVItem struct {
	ID      int    `json:"id"`
	Message string `json:"message"`
}

// Checked is what vm_migrate_check answers.
type Checked struct {
	VMID        string    `json:"vmId"`
	VMName      string    `json:"vmName"`
	State       string    `json:"state"`
	Generation  int       `json:"generation"`
	SizeBytes   int64     `json:"sizeBytes"`
	MemoryBytes int64     `json:"memoryBytes"`
	Disks       []Disk    `json:"disks"`
	Adapters    []Adapter `json:"adapters"`
	Checkpoints int       `json:"checkpoints"`
	TPM         bool      `json:"tpm"`
	Destination string    `json:"destination"`
	Folder      string    `json:"folder"`
	Host        HostState `json:"host"`
	Ports       struct {
		Migration bool `json:"migration"`
		SMB       bool `json:"smb"`
	} `json:"ports"`
	HyperV   HyperVCheck `json:"hyperv"`
	Problems []Problem   `json:"problems"`
	Ready    bool        `json:"ready"`
}

var guid = `[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}`

var networkPair = regexp.MustCompile(`^` + guid + `=` + guid + `$`)

// checkNetworks takes "<adapterId>=<switchId>" pairs, comma-separated: the source's adapter, and the destination's switch it meets.
func checkNetworks(s string) string {
	if strings.TrimSpace(s) == "" {
		return ""
	}
	seen := map[string]bool{}
	for _, pair := range strings.Split(s, ",") {
		pair = strings.TrimSpace(pair)
		if !networkPair.MatchString(pair) {
			return "Give each adapter and its switch as adapter=switch, both by ID, comma-separated."
		}
		a := strings.ToLower(strings.SplitN(pair, "=", 2)[0])
		if seen[a] {
			return "An adapter is named twice."
		}
		seen[a] = true
	}
	return ""
}
