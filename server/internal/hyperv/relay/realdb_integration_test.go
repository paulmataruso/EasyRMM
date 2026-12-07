//go:build integration

package relay

import (
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// realEnv is the usual environment with the real SQLGuests on the migrated database in place of the fake lookup. rc.27
// shipped a console that answered 500 on every open because SQLGuests read a table no migration made; the fake hid it.
func realEnv(t *testing.T) *env {
	t.Helper()
	e := newEnv(t)
	svc, err := New(e.db, e.svc.audit, e.jobs, e.creds, SQLGuests{DB: e.db}, e.svc.cfg, nil)
	if err != nil {
		t.Fatal(err)
	}
	e.svc = svc
	return e
}

// The open path, authorize through LinkedGuest, on the migrated schema with no link and with a linked guest.
func TestOpenPathOnMigratedSchema(t *testing.T) {
	e := realEnv(t)
	// No link row: a running VM opens, console and guest RDP.
	e.open(e.admin, e.consoleIn(e.vm, e.admin))
	e.open(e.admin, e.guestIn(e.vm2, e.admin, "10.77.0.11"))
	// The download path shares authorize.
	if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.admin.caller, e.host, e.vm3, "10.1.2.3", ""); err != nil {
		t.Fatalf("console.rdp: %v", err)
	}
	// An Off and a Saved VM are refused for their state, never with a database error.
	for _, vm := range []string{e.vmOff, e.vmSaved} {
		for _, in := range []OpenInput{e.consoleIn(vm, e.admin), e.guestIn(vm, e.admin, "10.77.0.11")} {
			if _, err := e.svc.Open(e.ctx, e.admin.caller, in); !isStatus(err, apperr.KindConflict, "vm_not_running") {
				t.Errorf("%s %s: %v", in.Kind, vm, err)
			}
		}
		if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.admin.caller, e.host, vm, "10.1.2.3", ""); !isStatus(err, apperr.KindConflict, "vm_not_running") {
			t.Errorf("console.rdp %s: %v", vm, err)
		}
	}
	// A real link row: the linked computer's rights now count too.
	e.exec(`INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, guest_device_id, link_state)
		VALUES ($1, $2, $3, $4, $5, 'linked')`, e.host, e.vm3, e.org, e.site, e.guestDev)
	// guestDev is on site2; the technician has site 1 only, so the linked computer hides it.
	if _, err := e.svc.Open(e.ctx, e.tech.caller, e.consoleIn(e.vm3, e.tech)); err == nil {
		// the technician has no hyperv.console right either; either way it must be a refusal, not a pass
		t.Error("a technician without rights opened a linked VM")
	}
	if o := e.open(e.admin, e.consoleIn(e.vm3, e.admin)); o.res.SessionID == uuid.Nil {
		t.Error("no session for a linked VM")
	}
}

// A guest lookup that fails is a clear refusal (503 with a code), audited, and nothing reaches the agent.
func TestAuthorizeGuestLookupFailure(t *testing.T) {
	e := newEnv(t)
	e.gst.setErr(errors.New("relation \"hyperv_guests\" does not exist"))
	for _, in := range []OpenInput{e.consoleIn(e.vm, e.admin), e.guestIn(e.vm, e.admin, "10.77.0.11")} {
		_, err := e.svc.Open(e.ctx, e.admin.caller, in)
		if !isStatus(err, apperr.KindUnavailable, "guest_lookup_failed") {
			t.Errorf("%s: %v", in.Kind, err)
		}
	}
	if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.admin.caller, e.host, e.vm, "10.1.2.3", ""); !isStatus(err, apperr.KindUnavailable, "guest_lookup_failed") {
		t.Errorf("console.rdp: %v", err)
	}
	if e.jobs.count() != 0 {
		t.Error("a job was started")
	}
	// The state refusal comes before the lookup: an Off VM says so even while the lookup is broken.
	for _, vm := range []string{e.vmOff, e.vmSaved} {
		if _, err := e.svc.Open(e.ctx, e.admin.caller, e.consoleIn(vm, e.admin)); !isStatus(err, apperr.KindConflict, "vm_not_running") {
			t.Errorf("%s with a broken lookup: %v", vm, err)
		}
	}
}

// R2: the server refuses a guest RDP address that is never a VM's before it sends anything to the agent. The host's own
// address and another VM's address are not known to the server (the inventory holds no addresses); the host's agent
// refuses those with target_not_vm_address, so the test checks the job carries the VM and the address for that check.
func TestGuestAddressRefusedAtServer(t *testing.T) {
	e := newEnv(t)
	for _, addr := range []string{"169.254.169.254", "127.0.0.1", "fd00:ec2::254", "::ffff:169.254.169.254"} {
		if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm, e.admin, addr)); !isStatus(err, apperr.KindInvalid, "") {
			t.Errorf("%s: %v", addr, err)
		}
	}
	if e.jobs.count() != 0 {
		t.Errorf("%d jobs were started for refused addresses", e.jobs.count())
	}
	o := e.open(e.admin, e.guestIn(e.vm, e.admin, "10.77.0.99"))
	if o.p.Address != "10.77.0.99" || o.p.VMID != e.vm || o.p.Kind != hvaccess.KindGuestRDP {
		t.Errorf("the agent's job must carry the VM and the address it checks: %+v", o.p)
	}
}
