//go:build integration

package docs_test

import (
	"context"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// What the links and references answer when the request is cancelled, names
// nothing, or asks for too much, and the limit on a person's saves.
func TestLinkAndReferenceErrorPaths(t *testing.T) {
	e := newEnv(t)
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.globex})
	nothing := uuid.New()
	page, err := e.svc.CreatePage(e.ctx, tech, docs.PageSubjectOrganization, e.acme, docs.PageInput{Title: "P", Body: "b"})
	if err != nil {
		t.Fatal(err)
	}
	ref, err := e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "R", Manager: "keeper"})
	if err != nil {
		t.Fatal(err)
	}
	asset := e.asset(e.hq, e.acme)

	dead, cancel := context.WithCancel(e.ctx)
	cancel()
	for name, err := range map[string]error{
		"page assets":     mustErr(e.svc.PageAssets(dead, tech, page.ID)),
		"set page assets": mustErr(e.svc.SetPageAssets(dead, tech, page.ID, []uuid.UUID{asset})),
		"asset pages":     mustErr(e.svc.AssetPages(dead, tech, asset)),
		"list references": mustErr(e.svc.ListReferences(dead, tech, "organization", e.acme)),
		"get reference":   mustErr(e.svc.GetReference(dead, tech, ref.ID)),
		"create reference": mustErr(e.svc.CreateReference(dead, tech, "organization", e.acme,
			docs.ReferenceInput{Name: "x", Manager: "keeper"})),
		"update reference": mustErr(e.svc.UpdateReference(dead, tech, ref.ID, docs.ReferencePatch{Vault: ptr("v")})),
		"delete reference": e.svc.DeleteReference(dead, tech, ref.ID),
	} {
		if err == nil {
			t.Errorf("%s: a cancelled request succeeded", name)
		}
	}

	// Nothing named, and what another organization may not touch.
	for name, err := range map[string]error{
		"links of nothing":     mustErr(e.svc.PageAssets(e.ctx, tech, nothing)),
		"set links of nothing": mustErr(e.svc.SetPageAssets(e.ctx, tech, nothing, nil)),
		"update nothing":       mustErr(e.svc.UpdateReference(e.ctx, tech, nothing, docs.ReferencePatch{})),
		"delete nothing":       e.svc.DeleteReference(e.ctx, tech, nothing),
		"links of a stranger":  mustErr(e.svc.PageAssets(e.ctx, other, page.ID)),
		"site of nothing":      mustErr(e.svc.ListReferences(e.ctx, tech, "site", nothing)),
	} {
		if !errors.Is(err, apperr.ErrNotFound) {
			t.Errorf("%s: %v", name, err)
		}
	}
	// Too many assets for a reference, and a manager left out means "other", which needs a name.
	many := make([]uuid.UUID, docs.MaxReferenceAssets+1)
	for i := range many {
		many[i] = uuid.New()
	}
	if _, err := e.svc.UpdateReference(e.ctx, tech, ref.ID, docs.ReferencePatch{Assets: &many}); err == nil {
		t.Error("51 assets were linked to a reference")
	} else {
		e.invalid(err, "assets")
	}
	_, err = e.svc.CreateReference(e.ctx, tech, "organization", e.acme, docs.ReferenceInput{Name: "No manager"})
	e.invalid(err, "managerName")
	// Moving a reference's asset list around changes nothing the second time.
	same, err := e.svc.UpdateReference(e.ctx, tech, ref.ID, docs.ReferencePatch{Assets: &[]uuid.UUID{asset, asset}})
	if err != nil || len(same.Assets) != 1 {
		t.Fatalf("a repeated asset: %+v %v", same, err)
	}

	// A person's saves are limited to 60 a minute, links included.
	var last error
	for range 62 {
		_, last = e.svc.SetPageAssets(e.ctx, tech, page.ID, []uuid.UUID{})
		if last != nil {
			break
		}
	}
	var ae *apperr.Error
	if !errors.As(last, &ae) || ae.Code != "saving_too_fast" {
		t.Fatalf("after 60 saves: %v", last)
	}
}
