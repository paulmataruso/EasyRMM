package network

import "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"

// Switch is one virtual switch of the host.
type Switch struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	// Type is "external", "internal" or "private".
	Type string `json:"type"`
	// BoundAdapter is the description of the physical adapter an external switch is bound to; empty for the others.
	BoundAdapter      string `json:"boundAdapter"`
	AllowManagementOS bool   `json:"allowManagementOS"`
	// VMCount is how many virtual machines have an adapter on the switch.
	VMCount int    `json:"vmCount"`
	Notes   string `json:"notes"`
	// EmbeddedTeaming is Switch Embedded Teaming.
	EmbeddedTeaming bool `json:"embeddedTeaming"`
}

// PhysicalAdapter is a network adapter of the host.
type PhysicalAdapter struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description"`
	// LinkState is the adapter's status as an enum name in snake case ("up", "disconnected").
	LinkState string `json:"linkState"`
}

// SwitchList is the result of switch_list.
type SwitchList struct {
	Switches []Switch          `json:"switches"`
	Adapters []PhysicalAdapter `json:"adapters"`
	// ClusterNode says the host is a failover cluster node: a switch must exist under the same name on every node, and one is not
	// renamed or removed here.
	ClusterNode bool `json:"clusterNode"`
}

// SwitchChanged is the result of a switch change: the switch after it (none after a removal), and the values before and after.
type SwitchChanged struct {
	Done   bool    `json:"done"`
	Switch *Switch `json:"switch,omitempty"`
	// ClusterNode is set on a creation on a cluster node: the same name must be made on every node.
	ClusterNode bool    `json:"clusterNode,omitempty"`
	Old         *string `json:"old,omitempty"`
	New         *string `json:"new,omitempty"`
}

// Adapter is a VM's network adapter after a change.
type Adapter struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	SwitchID    string `json:"switchId"`
	SwitchName  string `json:"switchName"`
	Connected   bool   `json:"connected"`
	MAC         string `json:"mac"`
	DynamicMAC  bool   `json:"dynamicMac"`
	VLANMode    string `json:"vlanMode"`
	VLANID      int    `json:"vlanId"`
	MACSpoofing bool   `json:"macSpoofing"`
	DHCPGuard   bool   `json:"dhcpGuard"`
	RouterGuard bool   `json:"routerGuard"`
	// ClusterMonitored is "protected network": a failover cluster moves the VM away when the adapter's network is lost.
	ClusterMonitored bool `json:"clusterMonitored"`
}

// NicChanged is the result of an adapter change: the standard change result (the VM's row, old and new) and the adapter after it (none
// after a removal).
type NicChanged struct {
	hvlib.Changed
	Adapter *Adapter `json:"adapter,omitempty"`
	// ClusterRefreshed is set on a switch change of a clustered virtual machine: the cluster's copy of its configuration
	// was refreshed.
	ClusterRefreshed bool `json:"clusterRefreshed,omitempty"`
}
