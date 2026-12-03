//go:build integration

package docs_test

import (
	"context"
	"strings"
	"sync"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/mailer"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

type fakeNotifier struct {
	mu   sync.Mutex
	sent []string // "to: subject"
}

func (n *fakeNotifier) Available(context.Context) bool { return true }
func (n *fakeNotifier) SendAccountMail(_ context.Context, to string, m mailer.Message, _ mailer.AccountMail) error {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.sent = append(n.sent, to+": "+m.Subject)
	return nil
}
func (n *fakeNotifier) take() []string {
	n.mu.Lock()
	defer n.mu.Unlock()
	out := n.sent
	n.sent = nil
	return out
}

func TestQuotaNoticesAt80And100(t *testing.T) {
	e := newEnv(t)
	n := &fakeNotifier{}
	e.svc.SetNotifier(n)
	root := e.caller(rbac.Assignment{Role: rbac.RoleSuperAdmin})
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	user := func(email, role string, org *uuid.UUID) {
		var id uuid.UUID
		if err := e.super().QueryRow(e.ctx, `INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email).Scan(&id); err != nil {
			t.Fatal(err)
		}
		if _, err := e.super().Exec(e.ctx, `INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3)`, id, role, org); err != nil {
			t.Fatal(err)
		}
	}
	user("root@example.com", "super_admin", nil)
	user("acme-admin@example.com", "org_admin", &e.acme)
	user("globex-admin@example.com", "org_admin", &e.globex)
	if err := e.svc.SetQuota(e.ctx, root, e.acme, 1000); err != nil {
		t.Fatal(err)
	}
	make := func(title string, size int) *docs.Page {
		p, err := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: title, Format: docs.FormatText, Body: strings.Repeat("a", size)})
		if err != nil {
			t.Fatalf("%s: %v", title, err)
		}
		return p
	}
	sorted := func(s []string) string { return strings.Join(s, " | ") }

	make("below", 700) // 70%: nothing yet
	if got := n.take(); len(got) != 0 {
		t.Fatalf("a notice at 70%%: %v", got)
	}
	make("warn", 120) // 82%
	got := sorted(n.take())
	if !strings.Contains(got, "acme-admin@example.com: The documentation of Acme is 80% full") || !strings.Contains(got, "root@example.com") ||
		strings.Contains(got, "globex-admin") || strings.Count(got, "|") != 1 {
		t.Fatalf("80%% notice = %q", got)
	}
	make("still", 10) // 83%: told once
	if got := n.take(); len(got) != 0 {
		t.Fatalf("the same level told again: %v", got)
	}
	full := make("full", 170) // 100%
	if got := sorted(n.take()); !strings.Contains(got, "is full") || strings.Count(got, "|") != 1 {
		t.Fatalf("100%% notice = %q", got)
	}
	// Pages go on to 110% of the quota and are then refused; nothing more is told.
	make("over", 100) // 110%
	if _, err := e.svc.CreatePage(e.ctx, admin, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "over", Body: "x"}); err == nil {
		t.Error("stored past 110% of the quota")
	}
	if got := n.take(); len(got) != 0 {
		t.Fatalf("told again at 100%%: %v", got)
	}
	// Usage falls: the levels are forgotten, and told again when they come back.
	if err := e.svc.DeletePage(e.ctx, admin, full.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.EmptyPageTrash(e.ctx, admin, e.acme); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.CheckQuotaNotices(e.ctx); err != nil {
		t.Fatal(err)
	}
	if got := n.take(); len(got) != 0 {
		t.Fatalf("a notice at 83%%: %v", got) // 700+120+10 = 83%: still above 80, so no change
	}
	if n := e.count(`SELECT count(*) FROM doc_quota_notices WHERE organization_id = $1`, e.acme); n != 1 {
		t.Fatalf("%d levels kept, want the 80%% one", n)
	}
	// The deployment's limit tells the Super Administrators alone.
	if _, err := e.super().Exec(e.ctx, `INSERT INTO settings (key, value) VALUES ('doc.storage_limit_bytes', '1000')
		ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.CheckQuotaNotices(e.ctx); err != nil {
		t.Fatal(err)
	}
	got = sorted(n.take())
	if !strings.Contains(got, "root@example.com: The documentation stored on this server is 80% full") || strings.Contains(got, "admin@example.com") {
		t.Fatalf("deployment notice = %q", got)
	}
}
