package activedirectory

import (
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// SYSVOL replication (ADR-0136): how Group Policy's files get from one
// controller to the others.

const actionSysvolResume = "active_directory.sysvol_resume"

// DfsrEvent is an entry of a controller's DFS Replication log.
type DfsrEvent struct {
	ID      int        `json:"id"`
	At      *time.Time `json:"at"`
	Message string     `json:"message"`
}

// SysvolController is one controller's SYSVOL replication as seen from the one
// that ran the check. A null field could not be read from there.
type SysvolController struct {
	Name           string `json:"name"`
	Self           bool   `json:"self"`
	SysvolShared   *bool  `json:"sysvolShared"`
	NetlogonShared *bool  `json:"netlogonShared"`
	// State is DFS Replication's state of the SYSVOL folder, 0 to 5 (4 is normal).
	State  *int        `json:"state"`
	Events []DfsrEvent `json:"events"`
	// BacklogTo counts files waiting to go from the reading controller to this
	// one, BacklogFrom the other way.
	BacklogTo   *int   `json:"backlogTo"`
	BacklogFrom *int   `json:"backlogFrom"`
	NotRead     string `json:"notRead"`
}

// SysvolHealth is sysvol_health's result.
type SysvolHealth struct {
	Controller string `json:"controller"`
	Domain     string `json:"domain"`
	// Migration is the domain's SYSVOL migration state: eliminated (only DFS
	// Replication), redirected, prepared or start (the old File Replication
	// Service is still in use), or unknown.
	Migration string `json:"migration"`
	// Paused says SYSVOL replication on the reading controller is paused after
	// a dirty shutdown and can be resumed.
	Paused      bool               `json:"paused"`
	NotListed   int                `json:"notListed"`
	Controllers []SysvolController `json:"controllers"`
}

func dfsrActions() []winmod.Action {
	health := read("sysvol_health", "Check SYSVOL replication", 300, rbac.PermADView)
	health.Decode, health.CountField, health.Freshness = winmod.Typed[SysvolHealth](), "controllers", 5*time.Minute

	// No Active Directory credential: resuming is a WMI call on the computer
	// itself, made as the agent, and changes nothing in the directory.
	resume := write("sysvol_resume", "Resume SYSVOL replication", 120, rbac.PermADManage,
		[]winmod.Param{{Name: "device", Type: winmod.Name, Required: true, Max: 64}})
	resume.Decode, resume.Destructive, resume.Subject, resume.SubjectIsDeviceName = winmod.Typed[Done](), true, "device", true

	return []winmod.Action{health, resume}
}
