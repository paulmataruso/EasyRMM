// Package hyperv gathers the Hyper-V module's catalog (ADR-0099) for app.go: wiring one more sub-package is one line in
// Actions, and the wiring in app.go never changes.
package hyperv

import (
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/access"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/install"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/lifecycle"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/ops"
)

// Actions are every Hyper-V sub-package's catalog entries.
func Actions() []winmod.Action {
	var all []winmod.Action
	for _, a := range [][]winmod.Action{
		core.Actions(),
		lifecycle.Actions(),
		ops.Actions(),
		access.Actions(),
		install.Actions(),
	} {
		all = append(all, a...)
	}
	return all
}

// AlertKinds are the module's alert kinds and default policies. The foundation has none; the health package adds them.
func AlertKinds() monitoring.ModuleAlerts {
	return monitoring.ModuleAlerts{Module: modules.HyperV}
}
