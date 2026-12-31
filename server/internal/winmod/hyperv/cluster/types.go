package cluster

// Status is cluster_status: the failover cluster as this node sees it. State says whether there is one to read: "ok",
// "not_clustered", "service_stopped" (the Cluster service of a node is not running) or "tools_missing" (the node has no
// failover cluster PowerShell module). The lists are empty in every state but ok.
type Status struct {
	State     string `json:"state"`
	LocalNode string `json:"localNode"`
	Name      string `json:"name"`
	// ID is the cluster's own identifier, or "" when the node did not give one.
	ID      string   `json:"id"`
	Nodes   []Node   `json:"nodes"`
	Volumes []Volume `json:"volumes"`
	Roles   []Role   `json:"roles"`
	// CauRunning is whether a Cluster-Aware Updating run is in progress; null when the node could not say.
	CauRunning *bool `json:"cauRunning"`
	// MigrationPerformance is the node's live migration performance option ("tcpip", "compression" or "smb") and SMBEncryption
	// whether its file server requires encryption; null when the node could not say. A live migration is encrypted only with
	// both set on both nodes.
	MigrationPerformance *string `json:"migrationPerformance"`
	SMBEncryption        *bool   `json:"smbEncryption"`
	Truncated            bool    `json:"truncated"`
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
	// Stopped: the role was stopped as a whole (its configuration resource is offline too), so no node lists its virtual
	// machine. An offline role whose machine was only turned off is not stopped.
	Stopped bool `json:"stopped"`
}

// Started is what the receive, the move and the storage move answer (contract section 7.1): the operation's ID, its state
// and epoch. The runner does the work; Tasks follows it.
type Started struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
}

// RoleStarted is what cluster_role_start answers: the role's state and owner node after the start.
type RoleStarted struct {
	GroupID   string `json:"groupId"`
	State     string `json:"state"`
	OwnerNode string `json:"ownerNode"`
}

// RoleStopped is what cluster_role_stop and cluster_role_turn_off answer: the role's state and owner node and the virtual
// machine's state after the stop. Done is false when the machine had not reached its state, or the cluster had not shown
// the role offline, within the time the script waits.
type RoleStopped struct {
	Done      bool   `json:"done"`
	GroupID   string `json:"groupId"`
	State     string `json:"state"`
	OwnerNode string `json:"ownerNode"`
	VMState   string `json:"vmState"`
}
