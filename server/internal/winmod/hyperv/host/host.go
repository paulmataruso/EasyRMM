// Package host is ADR-0099's host settings, service restart, health and alerts work package (WP-H). P0 made this skeleton so the
// package is registered and its coverage floor exists; the builder fills it.
package host

import (
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Actions are the package's catalog entries.
func Actions() []winmod.Action { return nil }

// Alerts are the module's alert kinds and default policies (hyperv.AlertKinds returns them).
func Alerts() monitoring.ModuleAlerts { return monitoring.ModuleAlerts{Module: modules.HyperV} }
