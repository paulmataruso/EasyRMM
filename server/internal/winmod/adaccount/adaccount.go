// Package adaccount gives the module actions that need a domain user the
// organization's or the site's Active Directory account (ADR-0125). The server
// reads it from the keystore while it makes the job: it never passes through
// the browser, it is not in the job's signed parameters, and it is delivered
// sealed like any other secret of a job.
package adaccount

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Keystore opens the account; *keystore.Service is one.
type Keystore interface {
	OpenADAccountTx(ctx context.Context, tx pgx.Tx, org uuid.UUID, site *uuid.UUID, purpose string, details map[string]any) (*keystore.JobSecret, error)
	OpenADAccountByID(ctx context.Context, tx pgx.Tx, org, id uuid.UUID, purpose string, details map[string]any) (*keystore.JobSecret, error)
}

// The names of the actions that are about the account itself.
const (
	// ActionCheck has a domain controller try the account.
	ActionCheck = "active_directory.account_check"
	// ActionBackupShare sets a network share backup that signs in as the account.
	ActionBackupShare = "windows_backup.target_network_set_ad"
	// ActionTrustRepair repairs a member computer's trust with its domain (ADR-0129).
	ActionTrustRepair = "domain_member.trust_repair"
)

// noCredential are the changes of the Active Directory module whose scripts take
// no domain user: they run as the controller itself. Resuming SYSVOL replication
// writes nothing to the directory, and Add-KdsRootKey accepts no credential.
var noCredential = map[string]bool{
	"active_directory.sysvol_resume":   true,
	"active_directory.gmsa_kds_create": true,
}

// ParamAccount is the server-only parameter that names the account a test is
// of; without it an action uses the one that applies to its computer.
const ParamAccount = "_adAccount"

// Source hands the catalog the keystore, which is built after it.
type Source struct{ ks Keystore }

// Use sets the keystore. Until then every action that needs the account is
// refused, so that none runs as another identity by accident.
func (s *Source) Use(ks Keystore) { s.ks = ks }

// Wrap gives the actions that act as a domain user their Prepare: the changes
// of the Active Directory module, the account's test and the network share
// backup that signs in as the account.
func (s *Source) Wrap(actions []winmod.Action) []winmod.Action {
	for i := range actions {
		a := &actions[i]
		switch {
		case a.Name == ActionBackupShare:
			a.Prepare = s.required("backup_share", "user", "password")
		case a.Name == ActionTrustRepair:
			a.Prepare = s.required("domain_trust_repair", "credUser", "credPassword")
		case a.Name == ActionCheck:
			a.Prepare = s.required("ad_account_test", "credUser", "credPassword")
		case a.Module == modules.ActiveDirectory && a.Changes && !noCredential[a.Name]:
			a.Prepare = s.write
		}
	}
	return actions
}

func details(req winmod.PrepareRequest) map[string]any {
	d := map[string]any{"deviceId": req.Device.ID.String(), "action": req.Action.Name, "jobId": req.Job.String()}
	if req.Caller.Principal != nil {
		d["requestedBy"] = req.Caller.Principal.UserID.String()
	}
	return d
}

func (s *Source) open(ctx context.Context, tx pgx.Tx, req winmod.PrepareRequest, purpose string) (*keystore.JobSecret, error) {
	if s.ks == nil {
		return nil, apperr.Unavailable("keystore_unavailable", "The keystore is not available on this server.")
	}
	if v, ok := req.Params[ParamAccount].(string); ok {
		id, err := uuid.Parse(v)
		if err != nil {
			return nil, errors.New("adaccount: the account named is not an ID")
		}
		return s.ks.OpenADAccountByID(ctx, tx, req.Device.Org, id, purpose, details(req))
	}
	site := req.Device.Site
	return s.ks.OpenADAccountTx(ctx, tx, req.Device.Org, &site, purpose, details(req))
}

func secrets(j *keystore.JobSecret, user, password string) *winmod.Prepared {
	defer j.Wipe()
	return &winmod.Prepared{Secrets: map[string]string{user: j.Username, password: string(j.Secret)}}
}

// write is a change of the directory: made as the account when one is set, and
// as the controller itself (SYSTEM) when none is. A request that carries a
// user name of its own is that user's.
func (s *Source) write(ctx context.Context, tx pgx.Tx, req winmod.PrepareRequest) (*winmod.Prepared, error) {
	if _, typed := req.Params["credUser"]; typed {
		return nil, nil
	}
	j, err := s.open(ctx, tx, req, "ad_change")
	if err != nil || j == nil {
		return nil, err
	}
	return secrets(j, "credUser", "credPassword"), nil
}

// required is an action that is only about the account: with none set it is
// refused.
func (s *Source) required(purpose, user, password string) func(context.Context, pgx.Tx, winmod.PrepareRequest) (*winmod.Prepared, error) {
	return func(ctx context.Context, tx pgx.Tx, req winmod.PrepareRequest) (*winmod.Prepared, error) {
		j, err := s.open(ctx, tx, req, purpose)
		if err != nil {
			return nil, err
		}
		if j == nil {
			return nil, apperr.Conflict("no_ad_account", "No Active Directory account is set for this computer. Set one on the organization's or the site's Credentials page.")
		}
		return secrets(j, user, password), nil
	}
}
