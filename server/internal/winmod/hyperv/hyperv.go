// Package hyperv gathers the Hyper-V module's catalog (ADR-0099) for app.go: wiring one more sub-package is one line in
// Actions, and the wiring in app.go never changes.
package hyperv

import (
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/access"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/checkpoints"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/cluster"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/create"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/host"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/install"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/lifecycle"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/migrate"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/ops"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/replica"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/settings"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/storage"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/transfer"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/trust"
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
		create.Actions(),
		settings.Actions(),
		checkpoints.Actions(),
		storage.Actions(),
		network.Actions(),
		transfer.Actions(),
		host.Actions(),
		replica.Actions(),
		cluster.Actions(),
		trust.Actions(),
		guardian.Actions(),
		migrate.Actions(),
	} {
		all = append(all, a...)
	}
	return all
}

// AlertKinds are the module's alert kinds and default policies: the host and health package's.
func AlertKinds() monitoring.ModuleAlerts {
	return host.Alerts()
}
