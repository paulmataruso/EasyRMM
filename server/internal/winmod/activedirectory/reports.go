package activedirectory

import (
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The read-only account reports (ADR-0131): one action for the reports that
// are lists of accounts or groups, and one for the lockouts in a
// controller's Security log.

// reportNames are the lists account_report can make.
var reportNames = []string{"stale_users", "stale_computers", "never_logged_on", "password_never_expires",
	"password_not_required", "disabled", "expiring", "locked_out", "empty_groups"}

// ReportRow is a user, computer or group in a report.
type ReportRow struct {
	ID   string `json:"id"`
	Sam  string `json:"sam"`
	Name string `json:"name"`
	// Kind is user, computer or group.
	Kind            string `json:"kind"`
	UPN             string `json:"upn"`
	Enabled         bool   `json:"enabled"`
	LockedOut       bool   `json:"lockedOut"`
	PasswordExpired bool   `json:"passwordExpired"`
	// Controller says the computer is a domain controller.
	Controller        bool       `json:"controller"`
	CreatedAt         *time.Time `json:"createdAt"`
	LastLogonAt       *time.Time `json:"lastLogonAt"`
	PasswordLastSetAt *time.Time `json:"passwordLastSetAt"`
	AccountExpiresAt  *time.Time `json:"accountExpiresAt"`
	Protection
}

// Report is a page of account_report. Next is the cursor of the following
// page, null on the last. Days is what stale and expiring reports used.
type Report struct {
	Report     string      `json:"report"`
	Controller string      `json:"controller"`
	Days       int         `json:"days"`
	Items      []ReportRow `json:"items"`
	Next       *string     `json:"next"`
}

// Lockout is one lockout event, with the account as it is now; Account is
// null when it is not a user of the domain (any more).
type Lockout struct {
	At      *time.Time `json:"at"`
	Sam     string     `json:"sam"`
	Caller  string     `json:"caller"`
	Account *UserRow   `json:"account"`
}

// Lockouts is lockout_events' result: what one controller's Security log
// holds. LogStartsAt is the oldest event still in that log.
type Lockouts struct {
	Controller  string     `json:"controller"`
	PDCEmulator string     `json:"pdcEmulator"`
	IsPDC       bool       `json:"isPdc"`
	Days        int        `json:"days"`
	Items       []Lockout  `json:"items"`
	Truncated   bool       `json:"truncated"`
	LogStartsAt *time.Time `json:"logStartsAt"`
}

func reportsActions() []winmod.Action {
	report := read("account_report", "Run an account report", 180, rbac.PermADView,
		winmod.Param{Name: "report", Type: winmod.Enum, Required: true, Values: reportNames},
		winmod.Param{Name: "days", Type: winmod.Int, Min: 1, Max: 3650}, pAfter, pPageSize)
	report.Decode, report.CountField = winmod.Typed[Report](), "items"

	lockouts := read("lockout_events", "Read recent account lockouts", 180, rbac.PermADView,
		winmod.Param{Name: "days", Type: winmod.Int, Min: 1, Max: 90})
	lockouts.Decode, lockouts.CountField = winmod.Typed[Lockouts](), "items"

	return []winmod.Action{report, lockouts}
}
