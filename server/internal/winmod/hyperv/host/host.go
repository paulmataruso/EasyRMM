// Package host is ADR-0099's host settings, service restart and health work package (WP-H): the host's default folders, NUMA
// spanning and enhanced session mode, the restart of the Virtual Machine Management service, and the hourly health read the
// module's alerts judge (alerts.go).
package host

import (
	"embed"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Actions are the package's three actions (ADR-0099 section 4).
//
// host_set and service_restart are tier 2 with the computer's name typed. host_set drops only the host's status (the settings it
// shows), never the inventory the cluster guard and the alerts read; service_restart sets no Invalidates, so every Hyper-V
// snapshot is dropped (the service's state changed) and the hourly pass reads status, inventory and health again.
func Actions() []winmod.Action {
	set := hvlib.DeviceSubject(hvlib.Tier2(src, "host_set", "Change the Hyper-V host's settings", 120, rbac.PermHyperVManage, "device",
		hvlib.Device(),
		hvlib.Path("vmPath", false),
		hvlib.Path("vhdPath", false),
		winmod.Param{Name: "numaSpanning", Type: winmod.Bool},
		winmod.Param{Name: "enhancedSession", Type: winmod.Bool}))
	set.Decode, set.Wait, set.Invalidates = winmod.Typed[SetResult](), hvlib.WaitChange, []string{"hyperv.status"}
	set.AuditFromResult = []string{"old", "new"}

	restart := hvlib.DeviceSubject(hvlib.Tier2(src, "service_restart", "Restart the Hyper-V service", 120, rbac.PermHyperVManage, "device", hvlib.Device()))
	restart.Decode, restart.Wait = winmod.Typed[Restarted](), hvlib.WaitChange
	restart.AuditFromResult = []string{"old", "new"}

	health := hvlib.Read(src, "health", "Read the Hyper-V host's health", 300, rbac.PermHyperVView)
	health.Decode, health.Freshness, health.Schedule = winmod.Typed[Health](), 5*time.Minute, time.Hour

	return []winmod.Action{set, restart, health}
}
