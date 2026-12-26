package adapi

import (
	"context"
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/adaccount"
)

// Accounts reads the card of the Active Directory account; the keystore service is one.
type Accounts interface {
	ADAccountCardOf(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (*keystore.ADAccountCard, error)
}

// Runner starts a module action; the jobs service is one.
type Runner interface {
	RunWinmod(ctx context.Context, c access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error)
}

// accountTest is the run to follow and the controller that tries the account.
type accountTest struct {
	RunID      uuid.UUID `json:"runId"`
	DeviceID   uuid.UUID `json:"deviceId"`
	Controller string    `json:"controller"`
}

// testAccount has a domain controller sign in as the account that applies to an organization or a site (ADR-0125). The
// account is named to the job by the server alone; a request cannot name another.
func (a *API) testAccount(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := keystore.CredentialSubject(r.URL.Query().Get("subject"))
	if err != nil {
		return err
	}
	c := httpapi.Caller(r)
	card, err := a.accounts.ADAccountCardOf(r.Context(), c, kind, id)
	if err != nil {
		return err
	}
	if !card.CanTest {
		return apperr.Forbidden()
	}
	account := card.Own
	if account == nil {
		account = card.Inherited
	}
	if account == nil {
		return apperr.NotFound()
	}
	dc, err := a.svc.TestController(r.Context(), c, card.OrganizationID, card.SiteID, account.Username)
	if err != nil {
		return err
	}
	run, err := a.runner.RunWinmod(r.Context(), c, jobs.WinmodInput{DeviceID: dc.DeviceID, Action: adaccount.ActionCheck,
		Inject: map[string]any{adaccount.ParamAccount: account.ID.String()}})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, accountTest{RunID: run.RunID, DeviceID: dc.DeviceID, Controller: dc.Name})
	return nil
}
