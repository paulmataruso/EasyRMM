package hyperv

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/transfer"
)

// The server's half of export to a share and import with copy (ADR-0115 section 5, W3-5). The host reaches the share as its own computer
// account, so the server only decides which shares may be named: the computer that serves the share must be a device of the same
// organization on which the caller may manage Hyper-V, and the path must name that computer. That keeps a manager from exporting a domain
// controller to a share outside the organization. The organization's setting for unencrypted Hyper-V traffic decides whether the host must
// see an encrypted connection (share_unencrypted); the host reads the connection itself. Each request is audited on the computer that serves
// the share as well as on the host.

const (
	// CodeShareNotInOrg: the computer that serves the share is not one of the organization's, or the path does not name it.
	CodeShareNotInOrg = "share_not_in_org"
	// ShareEncryptionWarning is the audit note of a share request of an organization that allows unencrypted traffic.
	ShareEncryptionWarning = "The connection to the share is not required to be encrypted."

	// paramRequireEncryption is the server-only parameter that tells the script the connection must be encrypted.
	paramRequireEncryption = "_requireEncryption"
)

// usesShare says a request reaches a share: the export to a share, the check of an export on a share, and an import with a copy.
func usesShare(action string, params map[string]any) bool {
	switch action {
	case transfer.ActionExportShare, transfer.ActionShareCheck:
		return true
	case transfer.ActionImport:
		return str(params, "mode") == transfer.ModeCopy
	}
	return false
}

// checkShare is the preflight of a request that reaches a share: the computer that serves it, the organization's encryption setting and,
// for an export or an import, the generic preflight of an operation.
func (s *Service) checkShare(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	a, dev := req.Action, req.Device
	shareDevice, err := uuid.Parse(str(req.Params, "shareDeviceId"))
	if err != nil {
		return winmod.OperationCheck{}, apperr.Invalid("params.shareDeviceId", "Choose the computer that serves the share.")
	}
	var (
		org, site uuid.UUID
		name      string
	)
	notInOrg := apperr.Conflict(CodeShareNotInOrg, "The computer that serves the share is not one of this organization's computers. Choose it from the list.")
	switch err := tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM devices WHERE id = $1`, shareDevice).Scan(&org, &site, &name); {
	case errors.Is(err, pgx.ErrNoRows) || (err == nil && org != dev.Org):
		return winmod.OperationCheck{}, notInOrg
	case err != nil:
		return winmod.OperationCheck{}, err
	}
	if !req.Caller.Can(a.Permission, rbac.Site(org, site)) {
		return winmod.OperationCheck{}, apperr.Forbidden()
	}
	server, ok := transfer.ShareServer(str(req.Params, "path"))
	if !ok {
		return winmod.OperationCheck{}, apperr.Invalid("params.path", `Use a folder on a share, as \\server\share\folder.`)
	}
	// A full name is taken only when the computer itself reported it (a Hyper-V host's replication read); otherwise the short name.
	host, err := readReplicaHost(ctx, tx, shareDevice)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	fqdn := host.FQDN
	if fqdn == "" && strings.Contains(name, ".") {
		fqdn = name
	}
	if !serverIsHost(server, name, fqdn) {
		return winmod.OperationCheck{}, apperr.Conflict(CodeShareNotInOrg, "The share's path does not name the computer chosen. Write the path with that computer's name, as \\\\"+strings.SplitN(name, ".", 2)[0]+"\\share\\folder.")
	}
	var allowed bool
	if err := tx.QueryRow(ctx, `SELECT hyperv_allow_unencrypted_replica FROM organizations WHERE id = $1`, dev.Org).Scan(&allowed); err != nil {
		return winmod.OperationCheck{}, err
	}

	var chk winmod.OperationCheck
	if a.Operation != "" {
		if chk, err = s.checkStart(ctx, tx, req); err != nil {
			return chk, err
		}
	} else {
		chk.Inject = map[string]any{}
	}
	chk.Inject[paramRequireEncryption] = !allowed

	details := map[string]any{"request": a.Name, "path": str(req.Params, "path"), "shareOn": name, "host": dev.Name}
	if allowed {
		details["warning"] = ShareEncryptionWarning
	}
	if d, ok := chk.Data.(*opData); ok {
		d.peer = &peerData{detail: map[string]any{"shareDeviceId": shareDevice.String(), "sharePath": str(req.Params, "path")}, audit: details}
	}
	// On the computer that serves the share: its own log says who asked a host to reach it.
	if shareDevice != dev.ID {
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: req.Caller.Actor, Action: "hyperv.share_access", Outcome: audit.Success,
			OrganizationID: org, SiteID: site, DeviceID: shareDevice, TargetType: "device", TargetID: shareDevice.String(), Details: details}); err != nil {
			return winmod.OperationCheck{}, err
		}
	}
	return chk, nil
}
