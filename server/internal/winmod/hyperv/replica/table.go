package replica

import "sort"

// Table actions: what a request means to the replication state machine. A request's table action is not always its catalog name: a
// planned failover is two requests (prepare on the primary, switch over on the replica), and each is a row of its own.
const (
	TEnable            = "enable"
	TFailoverTestStart = "failover_test_start"
	TFailoverTestStop  = "failover_test_stop"
	TFailoverPrepare   = "failover_prepare"
	TFailoverCancel    = "failover_cancel"
	TFailoverSwitch    = "failover_switch"
	TReverse           = "reverse"
	TRemove            = "remove"
	TSuspend           = "suspend"
	TResume            = "resume"
	TResync            = "resync"
	// The unplanned failover (ADR-0115 section 6.2, W3-7b): raising the replica while the primary is down, then either completing it or
	// rolling it back. Replicating is the state Hyper-V shows on a replica whose primary is off (the spike's S9), so this row protects
	// nothing by itself: the server's two other gates and the typed acknowledgement do.
	TFailoverUnplanned = "failover_unplanned"
	TFailoverComplete  = "failover_complete"
	TFailoverRollback  = "failover_rollback"
)

// Rule is one allowed transition: the action may start when the VM's REAL replication mode and state (Get-VM's ReplicationMode and
// ReplicationState as snake case enum names) are these. Everything not listed is refused (replica_state). The script reads the state on the
// computer under the journal's mutex and again before every step; the server never decides this from a snapshot.
type Rule struct{ Action, Mode, State string }

// Rules is the (state, action) table. src/lib.txt carries the same rows (Get-RpTable); a test compares the two, so the host and the server
// cannot drift apart. Modes: none, primary, replica, test_replica, extended_replica. A test replica and an extended replica are never
// acted on (wave 3).
var Rules = []Rule{
	{TEnable, "none", "disabled"},

	{TFailoverTestStart, "replica", "replicating"},
	{TFailoverTestStop, "replica", "replicating"},

	{TFailoverPrepare, "primary", "replicating"},
	{TFailoverCancel, "primary", "prepared_for_failover"},

	{TFailoverSwitch, "replica", "replicating"},
	{TFailoverUnplanned, "replica", "replicating"},
	{TFailoverComplete, "replica", "failed_over_waiting_completion"},
	{TFailoverRollback, "replica", "failed_over_waiting_completion"},
	{TReverse, "replica", "failed_over_waiting_completion"},
	{TReverse, "replica", "failed_over"},

	{TSuspend, "primary", "replicating"},
	{TResume, "primary", "suspended"},
	{TResume, "primary", "error"},
	{TResync, "primary", "resynchronize_suspended"},

	{TRemove, "primary", "ready_for_initial_replication"},
	{TRemove, "primary", "initial_replication_in_progress"},
	{TRemove, "primary", "waiting_for_initial_replication"},
	{TRemove, "primary", "replicating"},
	{TRemove, "primary", "suspended"},
	{TRemove, "primary", "error"},
	{TRemove, "primary", "resynchronize_suspended"},
	// The placeholder a rolled-back replica_enable leaves on the replica host, which no first copy ever reached.
	{TRemove, "replica", "waiting_for_initial_replication"},
	{TRemove, "replica", "replicating"},
	{TRemove, "replica", "suspended"},
	{TRemove, "replica", "error"},
	{TRemove, "replica", "resynchronize_suspended"},
	{TRemove, "replica", "failed_over"},
}

// Allowed says whether the action may start on a VM in this mode and state.
func Allowed(action, mode, state string) bool {
	for _, r := range Rules {
		if r.Action == action && r.Mode == mode && r.State == state {
			return true
		}
	}
	return false
}

// AllowedFor lists the table actions that may start in this mode and state, sorted.
func AllowedFor(mode, state string) []string {
	var out []string
	seen := map[string]bool{}
	for _, r := range Rules {
		if r.Mode == mode && r.State == state && !seen[r.Action] {
			seen[r.Action] = true
			out = append(out, r.Action)
		}
	}
	sort.Strings(out)
	return out
}

// TableAction is the table action of a request: the catalog name (with or without "hyperv.") and its mode-like parameters. "" is an action
// the table does not govern (status, configure_host).
func TableAction(name string, params map[string]any) string {
	if len(name) > 7 && name[:7] == "hyperv." {
		name = name[7:]
	}
	str := func(k string) string { s, _ := params[k].(string); return s }
	switch name {
	case "replica_enable":
		return TEnable
	case "replica_failover_test":
		if str("mode") == "stop" {
			return TFailoverTestStop
		}
		return TFailoverTestStart
	case "replica_failover_planned":
		if str("mode") == "cancel" {
			return TFailoverCancel
		}
		return TFailoverPrepare
	case "replica_reverse":
		if b, _ := params["switchOver"].(bool); b {
			return TFailoverSwitch
		}
		return TReverse
	case "replica_failover_unplanned":
		return TFailoverUnplanned
	case "replica_failover_complete":
		return TFailoverComplete
	case "replica_failover_rollback":
		return TFailoverRollback
	case "replica_remove":
		return TRemove
	case "replica_suspend":
		return TSuspend
	case "replica_resume":
		return TResume
	case "replica_resync":
		return TResync
	}
	return ""
}

// Protection is what shields the replica VM's configuration and virtual TPM (rule 7): a VM with its ID is registered or planned on the
// computer, or a virtual TPM key of it is in use. Any one makes them protected, and nothing of this package ever reaches a file-deleting
// path, protected or not.
type Protection struct {
	Protected bool     `json:"protected"`
	Reasons   []string `json:"reasons"`
}
