package cluster

// Status is cluster_status: the failover cluster as this node sees it. State says whether there is one to read: "ok",
// "not_clustered", "service_stopped" (the Cluster service of a node is not running) or "tools_missing" (the node has no
// failover cluster PowerShell module). The lists are empty in every state but ok.
type Status struct {
	State     string   `json:"state"`
	LocalNode string   `json:"localNode"`
	Name      string   `json:"name"`
	Nodes     []Node   `json:"nodes"`
	Volumes   []Volume `json:"volumes"`
	Roles     []Role   `json:"roles"`
	// CauRunning is whether a Cluster-Aware Updating run is in progress; null when the node could not say.
	CauRunning *bool `json:"cauRunning"`
	Truncated  bool  `json:"truncated"`
}

// Node is one node of the cluster: its state is "up", "down", "paused", "joining" or "unknown".
type Node struct {
	Name  string `json:"name"`
	State string `json:"state"`
}

// Volume is a cluster shared volume. The sizes are null when the volume is not readable, and Redirected is null when
// the node could not say how the volume is reached.
type Volume struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	Path       string `json:"path"`
	SizeBytes  *int64 `json:"sizeBytes"`
	FreeBytes  *int64 `json:"freeBytes"`
	OwnerNode  string `json:"ownerNode"`
	State      string `json:"state"`
	Redirected *bool  `json:"redirected"`
}

// Role is a virtual machine's clustered role. It is addressed by GroupID and VMID; VMID is empty when the role's
// resource did not give one.
type Role struct {
	GroupID   string `json:"groupId"`
	VMID      string `json:"vmId"`
	Name      string `json:"name"`
	OwnerNode string `json:"ownerNode"`
	State     string `json:"state"`
}
