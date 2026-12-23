// Package cluster is the failover cluster work package of ADR-0115 (section 7). It reads only: the cluster as the node
// that is asked sees it.
package cluster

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

// Actions are the package's one action: cluster_status, stored and fresh for a minute.
func Actions() []winmod.Action {
	status := hvlib.Read(src, "cluster_status", "Read the failover cluster", 120, rbac.PermHyperVView)
	status.Decode, status.Freshness = winmod.Typed[Status](), time.Minute
	return []winmod.Action{status}
}
