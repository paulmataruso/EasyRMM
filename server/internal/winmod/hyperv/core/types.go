package core

import "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"

// Status is hyperv.status (ADR-0099 section 10). It is read with or without the Hyper-V PowerShell tools: Host,
// ReplicaServer is null without it; Counts is null (unknown, not zero) while the service does not run.
type Status struct {
	ServiceState      string         `json:"serviceState"`
	Tools             string         `json:"tools"`
	ToolsFeature      string         `json:"toolsFeature"`
	Supported         bool           `json:"supported"`
	OSBuild           int            `json:"osBuild"`
	HypervisorPresent bool           `json:"hypervisorPresent"`
	ServerCore        bool           `json:"serverCore"`
	Cluster           Cluster        `json:"cluster"`
	Host              *Host          `json:"host"`
	ReplicaServer     *ReplicaServer `json:"replicaServer"`
	Counts            map[string]int `json:"counts"`
	Volumes           []Volume       `json:"volumes"`
}

// Cluster says whether the computer is a failover cluster node and the cluster's name.
type Cluster struct {
	Node bool   `json:"node"`
	Name string `json:"name"`
}

// Host is what Get-VMHost says.
type Host struct {
	LogicalProcessors int       `json:"logicalProcessors"`
	MemoryBytes       int64     `json:"memoryBytes"`
	MemoryFreeBytes   int64     `json:"memoryFreeBytes"`
	VMPath            string    `json:"vmPath"`
	VHDPath           string    `json:"vhdPath"`
	NUMASpanning      bool      `json:"numaSpanning"`
	EnhancedSession   bool      `json:"enhancedSession"`
	DefaultVersion    string    `json:"defaultVersion"`
	Migration         Migration `json:"migration"`
}

// Migration is the host's live-migration settings.
type Migration struct {
	Enabled              bool     `json:"enabled"`
	Authentication       string   `json:"authentication"`
	Performance          string   `json:"performance"`
	MaxMigrations        int      `json:"maxMigrations"`
	MaxStorageMigrations int      `json:"maxStorageMigrations"`
	Networks             []string `json:"networks"`
}

// ReplicaServer is the host's Hyper-V Replica listener.
type ReplicaServer struct {
	Enabled         bool `json:"enabled"`
	AllowAnyServer  bool `json:"allowAnyServer"`
	KerberosPort    int  `json:"kerberosPort"`
	CertificatePort int  `json:"certificatePort"`
}

// Volume is the free space of a volume that holds a default path.
type Volume struct {
	Path      string `json:"path"`
	FreeBytes int64  `json:"freeBytes"`
	SizeBytes int64  `json:"sizeBytes"`
}

// Inventory is hyperv.inventory.
type Inventory = hvlib.Inventory

// VMPage is a page of hyperv.vm_list.
type VMPage struct {
	Items []hvlib.VMRow `json:"items"`
	Next  *string       `json:"next"`
	Total int           `json:"total"`
}

// VM is hyperv.vm_get: the list's row and the VM's settings, disks, adapters and services.
type VM struct {
	hvlib.VMRow
	Notes               string        `json:"notes"`
	Path                string        `json:"path"`
	CheckpointPath      string        `json:"checkpointPath"`
	SmartPagingPath     string        `json:"smartPagingPath"`
	AutoStartAction     string        `json:"autoStartAction"`
	AutoStartDelay      int           `json:"autoStartDelay"`
	AutoStopAction      string        `json:"autoStopAction"`
	CheckpointType      string        `json:"checkpointType"`
	Processor           *Processor    `json:"processor"`
	Memory              *Memory       `json:"memory"`
	Firmware            *Firmware     `json:"firmware"`
	Security            Security      `json:"security"`
	Disks               []Disk        `json:"disks"`
	DVDs                []DVD         `json:"dvds"`
	Adapters            []Adapter     `json:"adapters"`
	IntegrationServices []Integration `json:"integrationServices"`
	Metering            bool          `json:"metering"`
	Replication         Replication   `json:"replication"`
	CheckpointCount     int           `json:"checkpointCount"`
	ParentCheckpointID  string        `json:"parentCheckpointId"`
	Shielded            bool          `json:"shielded"`
	Job                 *Job          `json:"job"`
}

// Processor is a VM's processor settings.
type Processor struct {
	Count                int  `json:"count"`
	Reserve              int  `json:"reserve"`
	Maximum              int  `json:"maximum"`
	Weight               int  `json:"weight"`
	Compatibility        bool `json:"compatibility"`
	ExposeVirtualization bool `json:"exposeVirtualization"`
}

// Memory is a VM's memory settings.
type Memory struct {
	Dynamic  bool  `json:"dynamic"`
	Startup  int64 `json:"startup"`
	Minimum  int64 `json:"minimum"`
	Maximum  int64 `json:"maximum"`
	Buffer   int   `json:"buffer"`
	Priority int   `json:"priority"`
}

// Firmware is a generation 2 VM's firmware, or a generation 1 VM's BIOS start-up order.
type Firmware struct {
	SecureBoot bool     `json:"secureBoot"`
	Template   string   `json:"template"`
	BootOrder  []string `json:"bootOrder"`
}

// Security is a VM's TPM and shielding.
type Security struct {
	TPM      bool `json:"tpm"`
	Shielded bool `json:"shielded"`
}

// Disk is a hard disk drive of a VM and, when it could be read, its file.
type Disk struct {
	Controller string `json:"controller"`
	Number     int    `json:"number"`
	Location   int    `json:"location"`
	Path       string `json:"path"`
	VHD        *VHD   `json:"vhd"`
}

// VHD is what Get-VHD says about a disk's file.
type VHD struct {
	Format           string `json:"format"`
	Type             string `json:"type"`
	SizeBytes        int64  `json:"sizeBytes"`
	FileSizeBytes    int64  `json:"fileSizeBytes"`
	MinimumSizeBytes *int64 `json:"minimumSizeBytes"`
	ParentPath       string `json:"parentPath"`
}

// DVD is a DVD drive of a VM; Path is empty when it holds no image.
type DVD struct {
	Number   int    `json:"number"`
	Location int    `json:"location"`
	Path     string `json:"path"`
}

// Adapter is a network adapter of a VM.
type Adapter struct {
	ID         string   `json:"id"`
	Name       string   `json:"name"`
	SwitchID   string   `json:"switchId"`
	SwitchName string   `json:"switchName"`
	Connected  bool     `json:"connected"`
	MAC        string   `json:"mac"`
	DynamicMAC bool     `json:"dynamicMac"`
	VLANMode   string   `json:"vlanMode"`
	VLANID     int      `json:"vlanId"`
	IPs        []string `json:"ips"`
	// ClusterMonitored is the adapter's "protected network" setting, which a failover cluster acts on.
	ClusterMonitored bool `json:"clusterMonitored"`
}

// Integration is an integration service of a VM, by its GUID.
type Integration struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Enabled bool   `json:"enabled"`
	Status  string `json:"status"`
}

// Replication is a VM's replication state, mode and health, as enum names.
type Replication struct {
	State  string `json:"state"`
	Mode   string `json:"mode"`
	Health string `json:"health"`
}

// Job is a VMMS job (a row of hyperv.tasks).
type Job struct {
	ID string `json:"id"`
	// InstanceID is the job's InstanceID as Hyper-V returns it (case kept); the join key with an operation's journal entry.
	InstanceID string  `json:"instanceId"`
	Type       string  `json:"type"`
	TypeCode   int     `json:"typeCode"`
	VMID       string  `json:"vmId"`
	VMName     string  `json:"vmName"`
	Percent    int     `json:"percent"`
	State      string  `json:"state"`
	Started    *string `json:"started"`
	ErrorCode  int     `json:"errorCode"`
	Message    string  `json:"message"`
	// OpID and Step name the operation and the step that run this job, when a journal entry on the computer names it.
	OpID string `json:"opId,omitempty"`
	Step string `json:"step,omitempty"`
}

// Tasks is hyperv.tasks: the jobs running now and those that ended in the last hour.
type Tasks struct {
	Items []Job `json:"items"`
}

// Browse is hyperv.host_browse: the volumes and the default folders, or one folder's sub-folders and image files.
type Browse struct {
	Path      string          `json:"path"`
	Parent    string          `json:"parent"`
	Volumes   []BrowseVolume  `json:"volumes"`
	Defaults  []BrowseDefault `json:"defaults"`
	Items     []BrowseItem    `json:"items"`
	Truncated bool            `json:"truncated"`
}

// BrowseVolume is a fixed volume with its free space.
type BrowseVolume struct {
	Path      string `json:"path"`
	Label     string `json:"label"`
	FreeBytes int64  `json:"freeBytes"`
	SizeBytes int64  `json:"sizeBytes"`
}

// BrowseDefault is a folder Hyper-V uses by default.
type BrowseDefault struct {
	Label string `json:"label"`
	Path  string `json:"path"`
}

// BrowseItem is a folder, or an .iso, .vhd, .vhdx, .avhdx or .vmcx file.
type BrowseItem struct {
	Name      string  `json:"name"`
	Path      string  `json:"path"`
	Kind      string  `json:"kind"`
	SizeBytes int64   `json:"sizeBytes"`
	Modified  *string `json:"modified"`
}

// ToolsInstalled is hyperv.tools_install.
type ToolsInstalled struct {
	Installed     bool `json:"installed"`
	RestartNeeded bool `json:"restartNeeded"`
}

// HostEnhancedSession is hyperv.host_enhanced_session: the setting as the host reports it after the change.
type HostEnhancedSession struct {
	Enabled bool `json:"enabled"`
	Changed bool `json:"changed"`
}
