package host

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit"
)

// The module's six alert kinds (ADR-0099 section 9). Every kind but the first reads hyperv.health, which the host reads hourly.
const (
	KindServiceStopped       = "hyperv_service_stopped"
	KindVMCritical           = "hyperv_vm_critical"
	KindHeartbeatLost        = "hyperv_heartbeat_lost"
	KindCheckpointOld        = "hyperv_checkpoint_old"
	KindReplicationUnhealthy = "hyperv_replication_unhealthy"
	KindAutoStartVMOff       = "hyperv_autostart_vm_off"
	checkpointDefaultDays    = 7
	checkpointDaysMin        = 1
	checkpointDaysMax        = 100 // monitoring.RegisterModuleAlerts bounds a threshold at 100
	secondsPerDay            = 86400
	namesListed              = 5
	healthAction             = "hyperv.health"
	statusAction             = "hyperv.status"
	serviceRunning           = "running"
)

// AlertKinds are the kinds, in the order the console lists them.
func AlertKinds() []string {
	return []string{KindServiceStopped, KindVMCritical, KindHeartbeatLost, KindCheckpointOld, KindReplicationUnhealthy, KindAutoStartVMOff}
}

// names says which virtual machines, and only that: their names, the first few, then how many more.
func names(g Group) string {
	list := make([]string, 0, namesListed)
	for i, vm := range g.VMs {
		if i == namesListed {
			break
		}
		list = append(list, vm.Name)
	}
	out := strings.Join(list, ", ")
	if more := g.Count - len(list); more > 0 {
		out += fmt.Sprintf(" and %d more", more)
	}
	return out
}

// groupKind judges a kind that holds when its group has a virtual machine in it. A host whose service does not run says nothing
// about its virtual machines, so the snapshot is unknown then (an open alert stays as it is).
func groupKind(name, label string, grace bool, pick func(Health) Group, what string) monitoring.ModuleKind {
	return monitoring.ModuleKind{
		Name: name, Label: label, Module: modules.HyperV, Action: healthAction, Grace: grace,
		Eval: func(data json.RawMessage, _ *int) (monitoring.Verdict, error) {
			var h Health
			if err := json.Unmarshal(data, &h); err != nil || h.ServiceState != serviceRunning {
				return monitoring.Verdict{}, monitoring.ErrUnknown
			}
			if name == KindReplicationUnhealthy && !h.ReplicationApplies {
				return monitoring.Verdict{NotApplicable: true}, nil
			}
			g := pick(h)
			if g.Count < 1 {
				return monitoring.Verdict{Value: 0}, nil
			}
			return monitoring.Verdict{Holds: true, Value: float64(g.Count), Detail: what + ": " + names(g) + "."}, nil
		},
	}
}

// Alerts are the module's alert kinds and default policies (hyperv.AlertKinds returns them). Defaults are created once per
// organization and are idempotent by key.
func Alerts() monitoring.ModuleAlerts {
	days := checkpointDefaultDays
	return monitoring.ModuleAlerts{
		Module: modules.HyperV,
		Kinds: []monitoring.ModuleKind{
			rolekit.ServiceStoppedKind(modules.HyperV, KindServiceStopped, "Hyper-V service stopped", statusAction,
				func(data json.RawMessage) (string, error) {
					var st struct {
						ServiceState string `json:"serviceState"`
					}
					if err := json.Unmarshal(data, &st); err != nil {
						return "", monitoring.ErrUnknown
					}
					return st.ServiceState, nil
				}),
			groupKind(KindVMCritical, "Virtual machine in a critical state", false, func(h Health) Group { return h.Critical },
				"Virtual machines in a critical state"),
			groupKind(KindHeartbeatLost, "Virtual machine lost its heartbeat", true, func(h Health) Group { return h.HeartbeatLost },
				"Running virtual machines that lost their heartbeat"),
			{
				Name: KindCheckpointOld, Label: "Checkpoint kept too long", Module: modules.HyperV, Action: healthAction,
				Threshold: monitoring.ThresholdSpec{Used: true, Min: checkpointDaysMin, Max: checkpointDaysMax, Unit: "days"},
				Eval: func(data json.RawMessage, threshold *int) (monitoring.Verdict, error) {
					var h Health
					if err := json.Unmarshal(data, &h); err != nil || threshold == nil || h.ServiceState != serviceRunning {
						return monitoring.Verdict{}, monitoring.ErrUnknown
					}
					// The list is oldest first, so what is past the threshold is a prefix of it; a full list means at least that many.
					var over Group
					var oldest int64
					for _, c := range h.Checkpoints.Items {
						if c.AgeSeconds < int64(*threshold)*secondsPerDay {
							break
						}
						over.Count++
						over.VMs = append(over.VMs, Offender{Name: c.VMName})
						oldest = max(oldest, c.AgeSeconds)
					}
					if over.Count == 0 {
						return monitoring.Verdict{}, nil
					}
					return monitoring.Verdict{Holds: true, Value: float64(oldest / secondsPerDay),
						Detail: fmt.Sprintf("Virtual machines with a checkpoint older than %d day(s): %s.", *threshold, names(over))}, nil
				},
			},
			groupKind(KindReplicationUnhealthy, "Replication unhealthy", false, func(h Health) Group { return h.ReplicationBad },
				"Virtual machines whose replication is in a critical state"),
			groupKind(KindAutoStartVMOff, "Virtual machine set to start is off", true, func(h Health) Group { return h.AutoStartOff },
				"Virtual machines set to start with the host that are off"),
		},
		Defaults: []monitoring.DefaultPolicy{
			rolekit.ServiceStoppedDefault("service_stopped", "Hyper-V: service stopped", KindServiceStopped, 10, monitoring.SeverityCritical, true),
			{Key: "vm_critical", Name: "Hyper-V: virtual machine in a critical state", Kind: KindVMCritical, Severity: monitoring.SeverityCritical, Enabled: true,
				Description: "A virtual machine is in a critical state, such as running-critical, because its storage failed."},
			{Key: "heartbeat_lost", Name: "Hyper-V: virtual machine lost its heartbeat", Kind: KindHeartbeatLost, Minutes: 60, Severity: monitoring.SeverityWarning, Enabled: true,
				Description: "A running virtual machine stopped answering its heartbeat for the grace period; its guest may be hung."},
			{Key: "checkpoint_old", Name: "Hyper-V: checkpoint kept too long", Kind: KindCheckpointOld, Threshold: &days, Severity: monitoring.SeverityWarning, Enabled: true,
				Description: "A virtual machine has a checkpoint older than the threshold. Old checkpoints slow the disk and grow without limit."},
			{Key: "replication_unhealthy", Name: "Hyper-V: replication unhealthy", Kind: KindReplicationUnhealthy, Severity: monitoring.SeverityCritical, Enabled: true,
				Description: "A virtual machine's replication is in a critical state."},
			{Key: "autostart_vm_off", Name: "Hyper-V: virtual machine set to start is off", Kind: KindAutoStartVMOff, Minutes: 60, Severity: monitoring.SeverityWarning, Enabled: false,
				Description: "A virtual machine that is set to start with the host is off. Off by default: it is often turned off on purpose."},
		},
	}
}
