package jobs

import (
	_ "embed" // the ensure-package-managers script

	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The "ensure package managers" step (ADR-0107) is one of EasyRMM's own
// scripts: it makes sure winget and Chocolatey are installed and work on a
// Windows computer, and leaves a report that the agent reads into the
// inventory. It runs as a hidden job of the package-search kind (the same
// hidden kind, removed a minute after its run ends), so it needs no kind of
// its own; nothing reads its output, because the report is the answer.

//go:embed software/ensure-managers.ps1
var ensureManagersScript string

const (
	// ensureManagersTimeout is how long the step may run: it downloads two
	// package managers and what winget needs.
	ensureManagersTimeout = 1800
	// ensureManagersWaitHours is how long a run waits for a computer that is
	// offline when it was asked for.
	ensureManagersWaitHours = 4
)

// EnsurePackageManagers has a Windows computer make sure winget and
// Chocolatey are installed and working. trigger says why, for the audit
// record: "automatic" (the server's sweep) or "repair" (a person's button).
// The caller needs software.manage on the computer; the server's own sweep is
// the system caller. It returns once the job is queued.
func (s *Service) EnsurePackageManagers(ctx context.Context, c access.Caller, deviceID uuid.UUID, trigger string) error {
	sp := &spec{
		kind: KindSoftwareSearch, name: "Package managers (winget, Chocolatey)", shell: agentproto.ShellPowerShell,
		body: adminOnlyScript + ensureManagersScript, args: []string{}, timeout: ensureManagersTimeout,
		auditAction: "software.package_managers_ensure", details: map[string]any{"trigger": trigger},
	}
	r := rule{perm: rbac.PermSoftwareManage, verb: "manage software", platforms: []string{"windows"}, runsOn: "This step runs on",
		requires: agentproto.ShellRequires(agentproto.ShellPowerShell), what: "package manager checks"}
	_, err := s.create(ctx, c, ensureManagersWaitHours, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		return s.targets(ctx, tx, c, []uuid.UUID{deviceID}, r)
	})
	return err
}
