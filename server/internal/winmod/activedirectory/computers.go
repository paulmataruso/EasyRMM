package activedirectory

import (
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// ComputerDetail is computer_get's result. It never holds a LAPS password or
// a recovery key: only whether there is one.
type ComputerDetail struct {
	ID                string     `json:"id"`
	Sam               string     `json:"sam"`
	Name              string     `json:"name"`
	DNSName           string     `json:"dnsName"`
	OS                string     `json:"os"`
	OSVersion         string     `json:"osVersion"`
	OU                string     `json:"ou"`
	Enabled           bool       `json:"enabled"`
	Controller        bool       `json:"controller"`
	LastLogonApproxAt *time.Time `json:"lastLogonApproxAt"`
	PasswordLastSetAt *time.Time `json:"passwordLastSetAt"`
	CreatedAt         *time.Time `json:"createdAt"`
	Description       string     `json:"description"`
	ManagedBy         string     `json:"managedBy"`
	// LAPS is windows, legacy or none: which kind has stored a password.
	LAPS                string `json:"laps"`
	RecoveryKeys        int    `json:"recoveryKeys"`
	ProtectedFromDelete bool   `json:"protectedFromDelete"`
	// Refusal is why the computer is never changed; empty when it may be.
	Refusal string `json:"refusal"`
}

// ComputerDeleted is computer_delete's result.
type ComputerDeleted struct {
	Done                bool `json:"done"`
	RecoveryKeysDeleted int  `json:"recoveryKeysDeleted"`
}

// computersActions are the actions on one computer account (ADR-0129).
func computersActions() []winmod.Action {
	get := read("computer_get", "Read a computer account", 60, rbac.PermADView, pRead(pID))
	get.Decode = winmod.Typed[ComputerDetail]()

	enable := write("computer_enable", "Enable a computer account", 60, rbac.PermADManage, withCredential(pID))
	enable.Decode, enable.Destructive, enable.Subject = winmod.Typed[Done](), true, "id"

	disable := write("computer_disable", "Disable a computer account", 60, rbac.PermADManage, withCredential(pID))
	disable.Decode, disable.Destructive, disable.Subject = winmod.Typed[Done](), true, "id"

	move := write("computer_move", "Move a computer to another organizational unit", 60, rbac.PermADManage, withCredential(pID,
		winmod.Param{Name: "targetOu", Type: winmod.DN, Required: true}))
	move.Decode, move.Confirm, move.Subject = winmod.Typed[Done](), true, "id"

	del := write("computer_delete", "Delete a computer account", 120, rbac.PermADManage, withCredential(pID,
		winmod.Param{Name: "deleteRecoveryKeys", Type: winmod.Bool}))
	del.Decode, del.Destructive, del.Subject = winmod.Typed[ComputerDeleted](), true, "id"

	reset := write("computer_reset", "Reset a computer account", 60, rbac.PermADManage, withCredential(pID))
	reset.Decode, reset.Destructive, reset.Subject = winmod.Typed[Done](), true, "id"

	return []winmod.Action{get, enable, disable, move, del, reset}
}
