//go:build integration

package docs_test

import (
	"errors"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func wantSecretLines(t *testing.T, err error, what string, lines ...int) {
	t.Helper()
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Code != "secret_like_text" || !slices.Equal(ae.Lines, lines) || strings.Contains(ae.Message, "hunter2") {
		t.Fatalf("%s: %v", what, err)
	}
}

// A contact's note and a place's name warn like a page: refused once with the
// numbers of the lines, never the text, and saved when the person saw them.
func TestContactNoteAndPlaceNameWarnAboutSecrets(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	note := "Calls after 5\nwifi password: hunter2-hunter2"

	_, err := e.svc.CreateContact(e.ctx, tech, e.acme, docs.ContactInput{Name: "Ann", Note: note})
	wantSecretLines(t, err, "create contact", 2)
	if n := e.count(`SELECT count(*) FROM contacts`); n != 0 {
		t.Fatalf("a refused contact was kept")
	}
	ann, err := e.svc.CreateContact(e.ctx, tech, e.acme, docs.ContactInput{Name: "Ann", Note: note, AcknowledgeSecrets: true})
	if err != nil {
		t.Fatal(err)
	}
	en := e.entries("contact.create")
	if len(en) != 1 || en[0].Details["secretLinesAcknowledged"] != float64(1) {
		t.Fatalf("the audit record: %+v", en)
	}
	for _, x := range e.entries("contact.") {
		for _, v := range x.Details {
			if s, ok := v.(string); ok && strings.Contains(s, "hunter2") {
				t.Fatalf("the audit log holds the secret")
			}
		}
	}

	// Another field changes and the old line is not raised again; a new line is.
	name := "Ann Example"
	if _, err := e.svc.UpdateContact(e.ctx, tech, ann.ID, docs.ContactPatch{Name: &name}); err != nil {
		t.Fatalf("a change to the name: %v", err)
	}
	same := note + "\nmeet at the gate"
	if _, err := e.svc.UpdateContact(e.ctx, tech, ann.ID, docs.ContactPatch{Note: &same}); err != nil {
		t.Fatalf("an old line raised again: %v", err)
	}
	worse := same + "\nAPI key: abc123def456"
	_, err = e.svc.UpdateContact(e.ctx, tech, ann.ID, docs.ContactPatch{Note: &worse})
	wantSecretLines(t, err, "update contact", 4)
	if _, err := e.svc.UpdateContact(e.ctx, tech, ann.ID, docs.ContactPatch{Note: &worse, AcknowledgeSecrets: true}); err != nil {
		t.Fatal(err)
	}

	// A place's name.
	_, err = e.svc.CreatePlace(e.ctx, tech, e.hq, docs.PlaceInput{Kind: "room", Name: "Server room pin: 4821"})
	wantSecretLines(t, err, "create place", 1)
	p, err := e.svc.CreatePlace(e.ctx, tech, e.hq, docs.PlaceInput{Kind: "room", Name: "Server room pin: 4821", AcknowledgeSecrets: true})
	if err != nil {
		t.Fatal(err)
	}
	renamed := "Comms room token: 99887766"
	_, err = e.svc.UpdatePlace(e.ctx, tech, p.ID, docs.PlacePatch{Name: &renamed})
	wantSecretLines(t, err, "rename place", 1)
	if _, err := e.svc.UpdatePlace(e.ctx, tech, p.ID, docs.PlacePatch{Name: &renamed, AcknowledgeSecrets: true}); err != nil {
		t.Fatal(err)
	}
	kind := "building"
	if _, err := e.svc.UpdatePlace(e.ctx, tech, p.ID, docs.PlacePatch{Kind: &kind}); err != nil {
		t.Fatalf("a change of kind raised the old name again: %v", err)
	}
}

// In a CSV import a note whose lines look like secrets is a row's problem
// unless the person allows it, and nothing is written meanwhile.
func TestImportWarnsAboutSecretsInNotes(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	csv := "name,note\nAnn,Calls after 5\nBea,\"login\npassword: hunter2-hunter2\"\n"
	res, err := e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(csv), false, false)
	if err != nil || res.Applied || len(res.Errors) != 1 || res.Errors[0].Row != 2 || res.Errors[0].Column != "note" ||
		!strings.Contains(res.Errors[0].Message, "look like a password") || strings.Contains(res.Errors[0].Message, "hunter2") {
		t.Fatalf("import = %+v %v", res, err)
	}
	if n := e.count(`SELECT count(*) FROM contacts`); n != 0 {
		t.Fatalf("a refused import kept %d contacts", n)
	}
	res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(csv), false, true)
	if err != nil || !res.Applied || res.Created != 2 {
		t.Fatalf("allowed import = %+v %v", res, err)
	}
	if en := e.entries("contact.import"); len(en) != 1 || en[0].Details["acknowledgedSecrets"] != true {
		t.Fatalf("the audit record: %+v", en)
	}
	// A row that leaves the note as it is does not raise it again.
	list, _, _ := e.svc.ListContacts(e.ctx, admin, e.acme, docs.ContactQuery{Limit: 50})
	var bea string
	for _, c := range list {
		if c.Name == "Bea" {
			bea = c.ID.String()
		}
	}
	again := "id,name,note\n" + bea + ",Bea Example,\"login\npassword: hunter2-hunter2\"\n"
	res, err = e.svc.ImportContacts(e.ctx, admin, e.acme, []byte(again), false, false)
	if err != nil || !res.Applied || res.Updated != 1 {
		t.Fatalf("an old line raised again: %+v %v", res, err)
	}

	// Assets.
	acsv := "site,notes\nHQ,\"rack\ntoken: abcdef123456\"\n"
	res, err = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(acsv), false, false)
	if err != nil || res.Applied || len(res.Errors) != 1 || res.Errors[0].Column != "notes" || strings.Contains(res.Errors[0].Message, "abcdef") {
		t.Fatalf("asset import = %+v %v", res, err)
	}
	res, err = e.svc.ImportAssets(e.ctx, admin, e.acme, []byte(acsv), false, true)
	if err != nil || !res.Applied || res.Created != 1 {
		t.Fatalf("allowed asset import = %+v %v", res, err)
	}
}
