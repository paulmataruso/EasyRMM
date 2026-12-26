package agentinstall

import (
	"context"
	"errors"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
)

// SavedAccounts gives the install the saved guest account that applies to a VM: the first of the host's group, site and organization
// accounts for guests (rdpcreds Resolve, the lowest level first). The host's own saved credentials are not used: they are for signing in to
// the host, not to the machines on it. The password is opened for this one use, with the person's session, step-up and right to remote
// desktop checked and the use audited as for any session; a refusal there leaves the install to ask for an account once.
type SavedAccounts struct{ creds *rdpcreds.Service }

// NewSavedAccounts is the resolver over the saved-account store.
func NewSavedAccounts(creds *rdpcreds.Service) SavedAccounts { return SavedAccounts{creds} }

// ResolveGuestAccount implements Resolver.
func (h SavedAccounts) ResolveGuestAccount(ctx context.Context, c access.Caller, r ResolveRequest) (Account, bool, error) {
	if c.Principal == nil {
		return Account{}, false, nil
	}
	list, err := h.creds.Resolve(ctx, c, r.Host, rdpcreds.AccountGuest)
	if err != nil {
		if ae, ok := apperr.As(err); ok && ae.Kind == apperr.KindNotFound {
			return Account{}, false, nil
		}
		return Account{}, false, err
	}
	for _, cand := range list {
		if cand.Level == rdpcreds.LevelDevice {
			continue
		}
		op, err := h.creds.OpenForHyperv(ctx, rdpcreds.HypervUse{Purpose: rdpcreds.PurposeGuestRDP, VMID: r.VMID, Use: rdpcreds.Use{
			CredentialID: cand.ID, Session: r.WebSession, User: c.Principal.UserID, Organization: r.Org, Site: r.Site, Device: r.Host, ClientIP: r.SourceIP}})
		if errors.Is(err, rdpcreds.ErrRefused) {
			return Account{}, false, nil
		}
		if err != nil {
			return Account{}, false, err
		}
		user := op.Username
		if op.Domain != "" {
			user = op.Domain + `\` + op.Username
		}
		return Account{User: user, Password: hvaccess.Secret(op.Password)}, true, nil
	}
	return Account{}, false, nil
}

// ADAccounts opens the organization's or a site's Active Directory account (ADR-0125); the keystore service is one. It answers nil
// and no error when none is set, and audits each opening.
type ADAccounts interface {
	OpenADAccount(ctx context.Context, org uuid.UUID, site *uuid.UUID, purpose string, details map[string]any) (*keystore.JobSecret, error)
}

// SetADAccounts gives the service the Active Directory account. Until it is set a request for it is refused.
func (s *Service) SetADAccounts(a ADAccounts) {
	s.mu.Lock()
	s.ad = a
	s.mu.Unlock()
}

// useADAccount fills a Windows guest's account from the Active Directory account of the host's site. The request must carry no
// account of its own.
func (s *Service) useADAccount(ctx context.Context, c access.Caller, host, org, site uuid.UUID, os, vmID string, a *Account, x *SSH) error {
	if typed(*a, x) || os != hvaccess.GuestOSWindows {
		return apperr.Invalid("useAdAccount", "The Active Directory account is used on its own, and only for a Windows machine.")
	}
	s.mu.Lock()
	ad := s.ad
	s.mu.Unlock()
	if ad == nil {
		return apperr.Unavailable("keystore_unavailable", "The keystore is not available on this server.")
	}
	details := map[string]any{"deviceId": host.String(), "vmId": vmID, "action": "hyperv.agent_install"}
	if c.Principal != nil {
		details["requestedBy"] = c.Principal.UserID.String()
	}
	j, err := ad.OpenADAccount(ctx, org, &site, "hyperv_agent_install", details)
	if err != nil {
		return err
	}
	if j == nil {
		return apperr.Conflict("no_ad_account", "No Active Directory account is set for this computer. Set one on the organization's or the site's Credentials page.")
	}
	a.User, a.Password = j.Username, hvaccess.Secret(j.Secret)
	return nil
}
