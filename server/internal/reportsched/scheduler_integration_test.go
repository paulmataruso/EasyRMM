//go:build integration

package reportsched

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/mailer"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/reports"
	"github.com/paulmataruso/easyrmm/server/internal/schedule"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type sent struct {
	to  []string
	msg mailer.Message
}

type fakeMail struct{ got []sent }

func (f *fakeMail) SendNotification(_ context.Context, to []string, msg mailer.Message) ([]mailer.Outcome, error) {
	f.got = append(f.got, sent{to, msg})
	return nil, nil
}

type principals map[uuid.UUID]*rbac.Principal

func (p principals) LoadPrincipal(_ context.Context, id uuid.UUID) (*rbac.Principal, error) {
	return p[id], nil
}

func TestScheduledReports(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	exec := func(sql string, args ...any) (id uuid.UUID) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := exec(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	hq := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform) VALUES ($1, $2, 'PC1', 'pc1', 'windows') RETURNING id`, acme, hq)
	userID := exec(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, err := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	if err != nil {
		t.Fatal(err)
	}
	c := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "admin"})
	tech := exec(`INSERT INTO users (email, display_name) VALUES ('tech@acme.test', 'Tech') RETURNING id`)
	tp, _ := rbac.NewPrincipal(tech, []rbac.Assignment{{Role: rbac.RoleTechnician, OrganizationID: acme}})
	tc := access.User(tp, auth.DataScope(tp), audit.Actor{Type: audit.ActorUser, ID: tech, Label: "tech"})

	mail := &fakeMail{}
	au := audit.New(db, nil)
	s := NewScheduler(db, au, reports.New(db, au), principals{userID: p}, auth.DataScope, mail, slog.New(slog.NewTextHandler(io.Discard, nil)))

	in := ScheduledInput{OrganizationID: acme, Name: "Weekly devices", ReportName: "devices", Recipients: []string{"boss@example.com"},
		Schedule: schedule.Schedule{Kind: schedule.KindDaily, At: "06:00"}}
	if _, err := s.Create(ctx, tc, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("technician create: %v", err)
	}
	r, err := s.Create(ctx, c, in)
	if err != nil {
		t.Fatal(err)
	}
	if r.NextRunAt == nil || !r.Enabled || r.Format != FormatCSV {
		t.Fatalf("created: %+v", r)
	}
	if l, _ := s.List(ctx, tc, uuid.Nil, uuid.Nil); len(l) != 0 {
		t.Errorf("technician lists %d", len(l))
	}
	if l, _ := s.List(ctx, c, uuid.Nil, uuid.Nil); len(l) != 1 {
		t.Errorf("admin lists %d", len(l))
	}
	other := in
	other.OrganizationID = globex
	if _, err := s.Create(ctx, c, other); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("other organization: %v", err)
	}

	if _, err := s.RunNow(ctx, c, r.ID); err != nil {
		t.Fatal(err)
	}
	if len(mail.got) != 1 || len(mail.got[0].msg.Attachments) != 1 {
		t.Fatalf("run now sent %+v", mail.got)
	}
	if got, _ := s.Get(ctx, c, r.ID); got.LastStatus != "sent" {
		t.Errorf("status %q", got.LastStatus)
	}

	// Due now: Fire sends once and moves on.
	s.now = func() time.Time { return r.NextRunAt.Add(time.Minute) }
	if err := s.Fire(ctx); err != nil {
		t.Fatal(err)
	}
	if len(mail.got) != 2 {
		t.Fatalf("fire sent %d", len(mail.got))
	}
	if err := s.Fire(ctx); err != nil || len(mail.got) != 2 {
		t.Fatalf("second fire sent again: %v %d", err, len(mail.got))
	}

	off := false
	in.Enabled, in.Format = &off, FormatHTML
	u, err := s.Update(ctx, c, r.ID, in)
	if err != nil || u.Enabled || u.NextRunAt != nil || u.Format != FormatHTML {
		t.Fatalf("update: %v %+v", err, u)
	}
	if err := s.Delete(ctx, c, r.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Get(ctx, c, r.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("after delete: %v", err)
	}
}
