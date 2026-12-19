package network

import (
	"context"
	"slices"
	"sync/atomic"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

// External virtual switches (WP-X). A change of one can cut the host off its own network, so each of the three actions is a revertible
// change (package changes, ADR-0101): the host arms the way back before it touches the switch, keeps the deadline itself, and puts the
// switch back unless a person keeps the change. The server cannot lengthen the window; the keep is the only way to end the change early,
// and it is taken only while the host's record is armed and not due.

// ChangeModule is the device_changes module of these changes.
const ChangeModule = "hyperv_switch"

// The external switch actions.
const (
	ActionExternalCreate = "hyperv.switch_external_create"
	ActionExternalSet    = "hyperv.switch_external_set"
	ActionExternalRemove = "hyperv.switch_external_remove"
)

// The window the host waits for the keep, in seconds: at least three minutes (the probe alone can take half a minute, and the keep makes
// its way over a path that may be flapping), at most five. The host holds it.
const (
	WindowMin = 180
	WindowMax = 300
)

// externalTimeout is the script's time limit: the arming (a dry run of up to half a minute), the switch change and the self-check.
const externalTimeout = 240

// ExternalChange is what the host says of the change an external switch action armed.
type ExternalChange struct {
	OpID          string `json:"opId"`
	State         string `json:"state"`
	DeadlineUTC   string `json:"deadlineUtc"`
	WindowSeconds int    `json:"windowSeconds"`
}

// ExternalChanged is the result of an external switch action: what was done, and the change that holds it until it is kept.
type ExternalChanged struct {
	Done   bool           `json:"done"`
	Switch *Switch        `json:"switch,omitempty"`
	Old    *string        `json:"old,omitempty"`
	New    *string        `json:"new,omitempty"`
	Change ExternalChange `json:"change"`
}

// changeParams are what every external action takes: the operation ID the console made, and the window (required: the console says it,
// and the host holds it).
func changeParams() []winmod.Param {
	return []winmod.Param{
		{Name: winmod.ParamOpID, Type: winmod.GUID, Required: true},
		{Name: winmod.ParamWindow, Type: winmod.Int, Required: true, Min: WindowMin, Max: WindowMax},
	}
}

func adapterParam(required bool) winmod.Param {
	return winmod.Param{Name: "adapterId", Type: winmod.GUID, Required: required}
}

// external makes an action of the external family from a tier 3 action: a change that is armed on the computer first.
func external(a winmod.Action) winmod.Action {
	a.Invalidates, a.AuditFromResult, a.Wait = drops, auditFields, hvlib.WaitTier3
	a.Decode = winmod.Typed[ExternalChanged]()
	a.Change = &winmod.ChangeSpec{Module: ChangeModule}
	a.Prepare = prepareChange
	return a
}

// externalCreate makes an external switch on a spare physical adapter: tier 3 (typed confirmation and step-up), hyperv.manage.
func externalCreate() winmod.Action {
	return external(hvlib.Tier3(src, "switch_external_create", "Create an external virtual switch", externalTimeout, rbac.PermHyperVManage, "name",
		append([]winmod.Param{hvlib.NewName("name"), adapterParam(true), notes()}, changeParams()...)...))
}

// externalSet changes an external switch, or turns another switch into one: tier 3, hyperv.manage.
func externalSet() winmod.Action {
	a := external(hvlib.Tier3(src, "switch_external_set", "Change an external virtual switch", externalTimeout, rbac.PermHyperVManage, "switchName",
		append([]winmod.Param{switchID(), existingName("switchName"), optionalNewName("newName"), notes(), adapterParam(false),
			{Name: "switchType", Type: winmod.Enum, Values: switchTypes}}, changeParams()...)...))
	a.Check = checkExternalSet
	return a
}

// externalRemove removes an external switch: tier 3, hyperv.destroy (it takes a network away).
func externalRemove() winmod.Action {
	return external(hvlib.Tier3(src, "switch_external_remove", "Remove an external virtual switch", externalTimeout, rbac.PermHyperVDestroy, "switchName",
		append([]winmod.Param{switchID(), existingName("switchName")}, changeParams()...)...))
}

// checkExternalSet refuses a change that changes nothing, and one that both binds an adapter and lets go of it.
func checkExternalSet(p map[string]any) error {
	f := apperr.Fields{}
	f.Check(present(p, "newName") || present(p, "notes") || present(p, "adapterId") || present(p, "switchType"),
		"params.newName", "Give a new name, new notes, an adapter or a new type.")
	f.Check(!present(p, "adapterId") || !present(p, "switchType"), "params.switchType", "Name an adapter or a new type, not both.")
	return f.Err()
}

// SettledFunc names the changes of a computer the server has closed as kept, reverted, undone or refused long enough ago that the computer may
// drop its records of them (changes.SettledIDs). Package switchchange, which may import package changes, sets it; this package may not (the
// changes package imports jobs, whose tests import this package).
type SettledFunc func(ctx context.Context, tx pgx.Tx, device uuid.UUID) ([]string, error)

var settledIDs atomic.Pointer[SettledFunc]

// SetSettledIDs sets where the settled changes of a computer come from. Call it while the server starts.
func SetSettledIDs(f SettledFunc) { settledIDs.Store(&f) }

// prepareChange adds the changes of this computer the server has settled (the server-only parameter _clean): the host drops its records
// of them when it arms this one, so that kept and reverted entries do not pile up in its registry. Without a source nothing is added; the
// host drops records over seven days old by itself.
func prepareChange(ctx context.Context, tx pgx.Tx, req winmod.PrepareRequest) (*winmod.Prepared, error) {
	f := settledIDs.Load()
	if f == nil {
		return &winmod.Prepared{}, nil
	}
	ids, err := (*f)(ctx, tx, req.Device.ID)
	if err != nil {
		return nil, err
	}
	return &winmod.Prepared{Inject: map[string]any{"_clean": ids}}, nil
}

// ExternalActions are the names of the three external switch actions.
func ExternalActions() []string {
	return []string{ActionExternalCreate, ActionExternalSet, ActionExternalRemove}
}

// IsExternal says whether the action name (hyperv.<name>) is one of the three external switch actions.
func IsExternal(name string) bool { return slices.Contains(ExternalActions(), name) }

// WriteActions are the switch and adapter writes of this package. The device-change gate refuses them while the computer has an open
// change (revert_pending), and a Hyper-V operation that is open refuses a change in return (changes.AddBlocker): the external actions
// open one of their own, and the others must not change a switch or an adapter while an external switch is on trial.
func WriteActions() []string {
	var out []string
	for _, a := range Actions() {
		if a.Changes {
			out = append(out, a.Name)
		}
	}
	return out
}
