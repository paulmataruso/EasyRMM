//go:build integration

package logsettings_test

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func (f *purgeFx) caller(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

// A purge of a moved device's earlier logs is shown, read-only and with who asked
// and when, to the manager of the organization the device is in now; only the old
// organization's manager may cancel it; others see nothing (ADR-0060).
func TestScheduledPurgeIsSeenReadOnlyByTheNewOrganizationsManager(t *testing.T) {
	f := newPurgeFx(t)
	acme := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	other := f.id(`INSERT INTO organizations (name) VALUES ('Initech') RETURNING id`)
	site := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Main') RETURNING id`, globex)
	dev := f.id(`INSERT INTO devices (organization_id, site_id, name, platform, agent_public_key, enrolled_at)
		VALUES ($1, $2, 'srv', 'linux', sha256('k'::bytea), now()) RETURNING id`, globex, site)
	f.exec(`INSERT INTO log_device_purges (device_id, organization_id, device_name, organization_name, requested_by, due_at)
		VALUES ($1, $2, 'srv', 'Acme', 'ana@acme.example', now() + interval '7 days')`, dev, acme)

	oldAdmin := f.caller("old@acme.example", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: acme})
	newAdmin := f.caller("new@globex.example", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: globex})
	stranger := f.caller("x@initech.example", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: other})

	got, err := f.svc.ScheduledPurges(f.ctx, oldAdmin, dev)
	if err != nil || len(got) != 1 || got[0].ReadOnly {
		t.Fatalf("the old organization's manager: %+v %v", got, err)
	}
	got, err = f.svc.ScheduledPurges(f.ctx, newAdmin, dev)
	if err != nil || len(got) != 1 || !got[0].ReadOnly || got[0].RequestedBy != "ana@acme.example" || got[0].RequestedAt.IsZero() {
		t.Fatalf("the new organization's manager: %+v %v", got, err)
	}
	if got, _ = f.svc.ScheduledPurges(f.ctx, stranger, uuid.Nil); len(got) != 0 {
		t.Fatalf("a stranger sees %+v", got)
	}
	// The new organization's manager cannot cancel it: for them it is not there.
	if err := f.svc.CancelScheduledPurge(f.ctx, newAdmin, got0ID(t, f, dev)); err == nil {
		t.Fatal("the new organization's manager cancelled it")
	}
	if err := f.svc.CancelScheduledPurge(f.ctx, oldAdmin, got0ID(t, f, dev)); err != nil {
		t.Fatal(err)
	}
}

func got0ID(t *testing.T, f *purgeFx, dev uuid.UUID) uuid.UUID {
	t.Helper()
	return f.id(`SELECT id FROM log_device_purges WHERE device_id = $1`, dev)
}
