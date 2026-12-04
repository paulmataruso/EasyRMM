package easypatch

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Both agents on every device (ADR-0096). The owner's rule is that installing
// one agent installs both. The install happens by itself (the sweep of
// installs, for organizations with automatic installs) or by hand; this file
// holds what makes the rule visible and repairable: the Repair button's step
// for a missing EasyPatch agent, and the warning that the engine has no
// package for a platform that devices run.

// Actions EnsureAgent takes.
const (
	// EnsureInstall: an install of the EasyPatch agent is waiting for the
	// device's next check-in.
	EnsureInstall = "install"
	// EnsureRelink: the agent is on the device but not linked to it; the
	// link is checked again within a minute.
	EnsureRelink = "relink"
)

// EnsureAgent is the Repair button's step for a device that lacks a linked
// EasyPatch agent: it queues the install, or has the link checked again when
// the agent is there but not linked. It needs patch.manage at the device
// (InstallAgent's check). ok says the step started; message says what it
// did, or why it could not.
func (s *Service) EnsureAgent(ctx context.Context, c access.Caller, deviceID uuid.UUID) (action string, ok bool, message string, err error) {
	if _, err := s.device(ctx, c, deviceID, rbac.PermPatchManage); err != nil {
		return "", false, "", err
	}
	var pa devices.PatchingAgent
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		pa, err = devices.PatchingAgentOf(ctx, tx, deviceID)
		return err
	})
	if err != nil {
		return "", false, "", err
	}
	switch pa.State {
	case devices.PatchingLinked, devices.PatchingNotApplicable:
		return "", true, "", nil
	case devices.PatchingInstalling:
		return EnsureInstall, true, pa.Reason, nil
	}
	res, err := s.InstallAgent(ctx, c, ActionInput{DeviceIDs: []uuid.UUID{deviceID}})
	if err != nil {
		// What stops the install (patching not connected, no signing key)
		// is said in words; a missing right is the caller's to see.
		var ae *apperr.Error
		if errors.As(err, &ae) && !errors.Is(err, apperr.ErrForbidden) && !errors.Is(err, apperr.ErrNotFound) {
			return EnsureInstall, false, ae.Message, nil
		}
		return "", false, "", err
	}
	if len(res.Results) == 1 && res.Results[0].OK {
		return EnsureInstall, true, "The EasyRMM agent installs the EasyPatch agent at its next check-in.", nil
	}
	why := ""
	if len(res.Results) == 1 {
		why = res.Results[0].Message
	}
	if pa.State == devices.PatchingNotLinked {
		// The agent is there: checking its link again is all that can be
		// done from here; the install path refuses an agent that exists.
		if err := s.recheckLink(ctx, deviceID); err != nil {
			return "", false, "", err
		}
		return EnsureRelink, true, "EasyRMM checks the EasyPatch agent's link again within a minute. Until then: " + pa.Reason, nil
	}
	return EnsureInstall, false, why, nil
}

// recheckLink makes a device's link due for the next pass.
func (s *Service) recheckLink(ctx context.Context, deviceID uuid.UUID) error {
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE easypatch_devices SET checked_at = NULL WHERE device_id = $1`, deviceID)
		return err
	})
	if err == nil {
		s.fleet.clear()
	}
	return err
}

// PackageGap is a platform and architecture that devices run and the
// patching engine has no EasyPatch agent package for.
type PackageGap struct {
	Platform string `json:"platform"`
	// Arch is the device's architecture as its EasyRMM agent reports it.
	Arch string `json:"arch"`
	// Format is "deb" or "rpm" for a Linux gap that only the devices of that
	// family feel (the engine has the other package), "" otherwise.
	Format string `json:"format,omitempty"`
	// Devices counts the enrolled devices of patched organizations that run
	// it; Without how many of them have no linked EasyPatch agent.
	Devices int `json:"devices"`
	Without int `json:"without"`
	// Message says it in words, for the console's warning.
	Message string `json:"message"`
}

// PackageGaps lists the platforms and architectures of the devices the
// caller sees for which the patching engine has no agent package, so that
// the EasyPatch agent cannot be installed on them. It is empty when patching
// is not connected (there is nothing to install then, and the connection has
// its own warning) and for a caller who does not manage patching anywhere.
func (s *Service) PackageGaps(ctx context.Context, c access.Caller) ([]PackageGap, error) {
	out := []PackageGap{}
	if !c.CanAnywhere(rbac.PermPatchManage) {
		return out, nil
	}
	_, cl, err := s.conn(ctx)
	if err != nil || cl == nil {
		return out, nil //nolint:nilerr // an engine that cannot be reached has its own warning
	}
	var groups []PackageGap
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		// A Linux device that reports dpkg takes the .deb, one that reports rpm
		// takes the .rpm; any other is judged by either.
		rows, err := tx.Query(ctx, `SELECT d.platform, coalesce(d.agent_arch, ''),
				CASE WHEN d.platform = 'linux' THEN CASE di.package_manager WHEN 'dpkg' THEN 'deb' WHEN 'rpm' THEN 'rpm' ELSE '' END ELSE '' END AS format,
				count(*), count(*) FILTER (WHERE pa.state <> 'linked')
			FROM devices d `+devices.PatchingAgentJoin+`
			LEFT JOIN device_inventory di ON di.device_id = d.id
			WHERE pa.state <> 'not_applicable' GROUP BY 1, 2, 3 ORDER BY 1, 2, 3`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var g PackageGap
			if err := rows.Scan(&g.Platform, &g.Arch, &g.Format, &g.Devices, &g.Without); err != nil {
				return err
			}
			groups = append(groups, g)
		}
		return rows.Err()
	})
	if err != nil || len(groups) == 0 {
		return out, err
	}
	pkgs, err := cl.AgentPackages(ctx)
	if err != nil {
		s.noteError(err)
		return out, nil
	}
	return gapsOf(groups, pkgs), nil
}

// gapsOf keeps the groups the engine's packages do not cover, most devices
// first. A group with a package format needs that format; one without needs
// any.
func gapsOf(groups []PackageGap, pkgs []AgentPackage) []PackageGap {
	out := []PackageGap{}
	for _, g := range groups {
		arch := agentproto.EasyPatchArch(g.Arch)
		if arch != "" && covered(pkgs, g.Platform, arch, g.Format) {
			continue
		}
		g.Message = gapMessage(g, arch)
		out = append(out, g)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Devices > out[j].Devices })
	return out
}

func covered(pkgs []AgentPackage, platform, arch, format string) bool {
	for _, p := range choosePackages(pkgs, "https://engine.invalid", platform, arch) {
		if format == "" || p.Format == format {
			return true
		}
	}
	return false
}

func gapMessage(g PackageGap, arch string) string {
	what := platformName(g.Platform) + " " + g.Arch
	switch g.Format {
	case agentproto.EasyPatchDeb:
		what = "Debian and Ubuntu Linux (.deb) " + g.Arch
	case agentproto.EasyPatchRPM:
		what = "Red Hat and Fedora Linux (.rpm) " + g.Arch
	}
	if arch == "" {
		what = platformName(g.Platform) + " on " + orUnknown(g.Arch) + " processors"
	}
	n := plural(g.Devices, "device")
	if g.Without > 0 {
		n += fmt.Sprintf(", %d without a linked EasyPatch agent", g.Without)
	}
	if arch == "" {
		return fmt.Sprintf("There is no EasyPatch agent for %s (%s), so it cannot be installed there.", what, n)
	}
	return fmt.Sprintf("The patching engine has no EasyPatch agent package for %s (%s), so it cannot be installed there. "+
		"Its packages are listed under Settings, Patching, Agent packages; update the patching engine to a release that has one.", what, n)
}

func orUnknown(s string) string {
	if strings.TrimSpace(s) == "" {
		return "unknown"
	}
	return s
}
