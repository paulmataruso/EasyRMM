//go:build integration

// The automatic account of a one-click open: the saved account that resolves, else a console's temporary account, else the
// refusal the viewer's window answers with one user name and password prompt.
package relay

import (
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
)

func (e *env) autoIn(kind, vm string, p *person) OpenInput {
	in := OpenInput{Host: e.host, VMID: vm, WebSession: p.web, Kind: kind, Credential: CredentialInput{Auto: true}, Size: Size{Width: 1280, Height: 720}}
	if kind == hvaccess.KindGuestRDP {
		e.seedFacts(vm, "10.77.0.11")
		in.Address = "10.77.0.11"
	}
	return in
}

func (e *env) modeOf(id uuid.UUID) string {
	var mode string
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT credential_mode FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&mode)
	}); err != nil {
		e.t.Fatal(err)
	}
	return mode
}

func TestAutoAccount(t *testing.T) {
	e := newEnv(t)
	host := rdpcreds.Candidate{ID: uuid.New(), Level: rdpcreds.LevelSite, Purpose: rdpcreds.AccountHost}

	// Nothing resolves: a console gets a temporary account.
	o := e.open(e.admin, e.autoIn(hvaccess.KindConsole, e.vm, e.admin))
	if mode := e.modeOf(o.res.SessionID); mode != hvaccess.CredentialModeTemporary {
		t.Errorf("no saved account: %s", mode)
	}
	if len(e.creds.all()) != 0 {
		t.Error("a saved credential was opened though none resolved")
	}

	// A host's saved account wins over the temporary one; it is the first of the chain, resolved for the host and the host purpose.
	e.creds.setChain(e.host, rdpcreds.AccountHost, host, rdpcreds.Candidate{ID: uuid.New()})
	o = e.open(e.admin, e.autoIn(hvaccess.KindConsole, e.vm2, e.admin))
	if mode := e.modeOf(o.res.SessionID); mode != hvaccess.CredentialModeSaved {
		t.Errorf("saved account mode %s", mode)
	}
	if u := e.creds.all(); len(u) != 1 || u[0].CredentialID != host.ID || u[0].Purpose != rdpcreds.PurposeConsole || u[0].Device != e.host {
		t.Errorf("uses %+v", u)
	}

	// A host that has refused a temporary account is not asked again: with nothing saved the answer is credential_needed, and
	// nothing was created.
	e.creds.setChain(e.host, rdpcreds.AccountHost)
	in := e.autoIn(hvaccess.KindConsole, e.vm3, e.admin)
	in.Credential.NoTemporary = true
	jobs := e.jobs.countAction(hvaccess.ActionRelayOpen)
	_, err := e.svc.Open(e.ctx, e.admin.caller, in)
	if !isStatus(err, apperr.KindConflict, "credential_needed") || e.jobs.countAction(hvaccess.ActionRelayOpen) != jobs {
		t.Errorf("no account anywhere: %v", err)
	}

	// A guest session resolves for the linked guest device, never for the host; an unlinked VM has nothing to resolve.
	g := e.autoIn(hvaccess.KindGuestRDP, e.vm2, e.admin)
	if _, err := e.svc.Open(e.ctx, e.admin.caller, g); !isStatus(err, apperr.KindConflict, "credential_needed") {
		t.Errorf("an unlinked guest: %v", err)
	}
	e.gst.link(e.vm3, e.guestDev)
	guest := rdpcreds.Candidate{ID: uuid.New(), Level: rdpcreds.LevelOrganization, Purpose: rdpcreds.AccountGuest}
	e.creds.setChain(e.guestDev, rdpcreds.AccountGuest, guest)
	e.open(e.admin, e.autoIn(hvaccess.KindGuestRDP, e.vm3, e.admin))
	u := e.creds.all()
	if last := u[len(u)-1]; last.CredentialID != guest.ID || last.Purpose != rdpcreds.PurposeGuestRDP || last.Device != e.guestDev {
		t.Errorf("guest use %+v", last)
	}

	// An automatic request carries nothing else, and is not for the Remote Desktop app's file.
	bad := e.autoIn(hvaccess.KindConsole, e.vm, e.admin)
	bad.Credential.Username = "x"
	if _, err := e.svc.Open(e.ctx, e.admin.caller, bad); !isStatus(err, apperr.KindInvalid, "") {
		t.Errorf("auto with an account: %v", err)
	}
}
