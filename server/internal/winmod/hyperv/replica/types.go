package replica

// Started is what an action that starts an operation answers (contract section 7.1): the operation's ID, its state and epoch. The job is the
// runner's to start, so jobId is null here; Tasks follows it.
type Started struct {
	OpID           string  `json:"opId"`
	JobID          *string `json:"jobId"`
	State          string  `json:"state"`
	Revision       int     `json:"revision"`
	Epoch          int     `json:"epoch"`
	AlreadyStarted bool    `json:"alreadyStarted"`
}

// Done is the answer of the two actions that finish in one call (a test failover and removing the replication): the values before and after
// as compact JSON text (the audit copies only text and numbers), and the VM's replication as it is now.
type Done struct {
	Done       bool       `json:"done"`
	Old        *string    `json:"old,omitempty"`
	New        *string    `json:"new,omitempty"`
	State      string     `json:"state"`
	Mode       string     `json:"mode"`
	Health     string     `json:"health"`
	Protection Protection `json:"protection"`
}

// Status is hyperv.replica_status: the host's replication settings when no VM is named, or one VM's replication when it is.
type Status struct {
	Scope string      `json:"scope"`
	Host  *HostStatus `json:"host"`
	VM    *VMStatus   `json:"vm"`
}

// HostStatus is the host's replication server: whether it accepts replicas, how, which primaries it allows and whether the firewall lets
// the Kerberos listener in, with the VMs of the host whose replication is on.
type HostStatus struct {
	FQDN           string          `json:"fqdn"`
	Enabled        bool            `json:"enabled"`
	Authentication string          `json:"authentication"`
	KerberosPort   int             `json:"kerberosPort"`
	AllowAnyServer bool            `json:"allowAnyServer"`
	Firewall       Firewall        `json:"firewall"`
	Authorizations []Authorization `json:"authorizations"`
	VMs            []ReplicatedVM  `json:"vms"`
	Truncated      bool            `json:"truncated"`
}

// Firewall is the built-in rule that lets the Kerberos (HTTP) listener in.
type Firewall struct {
	Present bool `json:"present"`
	Enabled bool `json:"enabled"`
}

// Authorization is one primary server the host accepts replicas from.
type Authorization struct {
	Primary    string `json:"primary"`
	Storage    string `json:"storage"`
	TrustGroup string `json:"trustGroup"`
}

// ReplicatedVM is a VM of the host whose replication is on.
type ReplicatedVM struct {
	ID     string `json:"id"`
	Name   string `json:"name"`
	State  string `json:"state"`
	Mode   string `json:"mode"`
	Health string `json:"health"`
	// Power is the VM's own state (off, running...): a failover is never started on a primary that is not off.
	Power string `json:"power"`
}

// VMStatus is one VM's replication, read on the computer under the journal's mutex. Allowed lists the table actions that may start now;
// Unencrypted says the relationship is Kerberos over HTTP, which is not encrypted on the network.
type VMStatus struct {
	VMID             string     `json:"vmId"`
	Name             string     `json:"name"`
	State            string     `json:"state"`
	Mode             string     `json:"mode"`
	Health           string     `json:"health"`
	Relationship     string     `json:"relationship"`
	PrimaryServer    string     `json:"primaryServer"`
	ReplicaServer    string     `json:"replicaServer"`
	ReplicaPort      int        `json:"replicaPort"`
	Authentication   string     `json:"authentication"`
	FrequencySeconds int        `json:"frequencySeconds"`
	Compression      bool       `json:"compression"`
	LastReplication  string     `json:"lastReplication"`
	PendingBytes     int64      `json:"pendingBytes"`
	MissedCycles     int        `json:"missedCycles"`
	Allowed          []string   `json:"allowed"`
	Protection       Protection `json:"protection"`
	Unencrypted      bool       `json:"unencrypted"`
	// Risks: "vtpm", "shielded", "secure_boot": a copy on another host may not start (a key protector belongs to the host it was made on).
	Risks []string `json:"risks"`
}

// RecoveryPoints is hyperv.replica_recovery_points: what a replica can be failed over to, newest first. A virtual machine that is not a
// replica has none.
type RecoveryPoints struct {
	VMID      string          `json:"vmId"`
	Mode      string          `json:"mode"`
	State     string          `json:"state"`
	Points    []RecoveryPoint `json:"points"`
	Truncated bool            `json:"truncated"`
}

// RecoveryPoint is one checkpoint of a Replica type: its ID, name, type (replica, app_consistent_replica, synced_replica) and time.
type RecoveryPoint struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Type      string `json:"type"`
	CreatedAt string `json:"createdAt"`
}
