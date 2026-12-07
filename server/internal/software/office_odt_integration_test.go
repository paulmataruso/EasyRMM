//go:build integration

package software

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// An .exe may be flagged as the organization's Office Deployment Tool (WP-O6): one per organization, only an
// .exe, size-checked for the input it becomes, offered to Office jobs through OfficeODT and never as a program
// to install.
func TestOfficeODTUploadStore(t *testing.T) {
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
	userID := exec(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, _ := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	admin := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "admin"})

	s := New(db, audit.New(db, nil), &fakeJobs{})
	s.UsePackages(t.TempDir())

	tool := append([]byte("MZ"), bytes.Repeat([]byte("odt"), 1000)...)
	sum := sha256.Sum256(tool)
	meta := PackageMeta{Filename: "officedeploymenttool_1.exe", Name: "Office Deployment Tool", Identifier: "Office Deployment Tool", OfficeODT: true}

	// Only an .exe.
	for _, name := range []string{"odt.msi", "odt.deb", "odt.rpm"} {
		bad := meta
		bad.Filename = name
		if _, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(tool), bad); err == nil {
			t.Errorf("%s was accepted as the Office Deployment Tool", name)
		}
	}
	// Nothing yet.
	if _, _, _, ok, err := s.OfficeODT(ctx, acme); err != nil || ok {
		t.Fatalf("before an upload: ok %v, %v", ok, err)
	}

	e, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(tool), meta)
	if err != nil {
		t.Fatal(err)
	}
	if !e.OfficeODT || e.Source != SourcePrivate || e.InstallerType != "exe" || e.SHA256 != hex.EncodeToString(sum[:]) {
		t.Fatalf("entry %+v", e)
	}
	var odtAudit int
	_ = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = 'software.package.upload' AND details->>'officeOdt' = 'true'`).Scan(&odtAudit)
	})
	if odtAudit != 1 {
		t.Errorf("%d audit rows say it is the Office Deployment Tool", odtAudit)
	}

	// A second tool for the organization is a conflict, and another organization is not affected.
	second := meta
	second.Identifier = "Another tool"
	if _, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(tool), second); !errors.Is(err, apperr.Conflict("odt_exists", "")) {
		t.Errorf("a second tool: %v", err)
	}
	if _, _, _, ok, err := s.OfficeODT(ctx, globex); err != nil || ok {
		t.Errorf("another organization is offered the tool: %v, %v", ok, err)
	}

	// A job opens exactly the uploaded file, with the hash recorded at upload.
	f, size, got, ok, err := s.OfficeODT(ctx, acme)
	if err != nil || !ok {
		t.Fatalf("OfficeODT: %v %v", ok, err)
	}
	b, _ := io.ReadAll(f)
	_ = f.Close()
	if !bytes.Equal(b, tool) || size != int64(len(tool)) || got != hex.EncodeToString(sum[:]) {
		t.Errorf("the tool: %d bytes, size %d, sha %s", len(b), size, got)
	}

	// A disabled tool is not offered; one that is not flagged never is.
	if _, err := s.UpdateEntry(ctx, admin, e.ID, EntryInput{Name: e.Name, Identifier: e.Identifier, Source: SourcePrivate, Enabled: ptrBool(false)}); err != nil {
		t.Fatal(err)
	}
	if _, _, _, ok, _ := s.OfficeODT(ctx, acme); ok {
		t.Error("a disabled tool is offered")
	}
	plain := PackageMeta{Filename: "setup.exe", Name: "Setup", Identifier: "Setup tool"}
	if _, err := s.UploadPackage(ctx, admin, globex, bytes.NewReader(tool), plain); err == nil {
		t.Error("an admin of another organization uploaded to Globex")
	}

	// The database refuses the flag on anything but a private .exe.
	err = db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO software_catalog (organization_id, name, identifier, source, office_odt) VALUES ($1, 'x', 'x', 'winget', true)`, globex)
		return err
	})
	if err == nil {
		t.Error("the flag was accepted on a winget entry")
	}

	// Deleting the tool lets the organization upload another.
	if err := s.DeletePackage(ctx, admin, e.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.UploadPackage(ctx, admin, acme, bytes.NewReader(tool), meta); err != nil {
		t.Errorf("an upload after deleting the tool: %v", err)
	}
}

func ptrBool(b bool) *bool { return &b }
