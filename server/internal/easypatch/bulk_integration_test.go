//go:build integration

package easypatch

import (
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// byID finds an item's outcome.
func byID(t *testing.T, out BulkOutcome, id uuid.UUID) BulkChange {
	t.Helper()
	for _, r := range out.Results {
		if r.ID == id {
			return r
		}
	}
	t.Fatalf("no result for %s in %+v", id, out)
	return BulkChange{}
}

// TestBulkUpdates: holding, releasing and removing many updates at once goes through the single actions, so
// each update has its own outcome and one that fails does not stop the rest.
func TestBulkUpdates(t *testing.T) {
	f := newFleetFixture(t)
	ctx := f.ctx

	// What is not a request.
	many := make([]uuid.UUID, maxBulkUpdates+1)
	for i := range many {
		many[i] = uuid.New()
	}
	for name, in := range map[string]BulkUpdatesInput{
		"an action that is not one": {Action: "delete", UpdateIDs: []uuid.UUID{openssl}},
		"no updates":                {Action: BulkHold},
		"too many updates":          {Action: BulkHold, UpdateIDs: many},
	} {
		if _, err := f.svc.BulkUpdates(ctx, f.orgAdmin, in); !isKind(err, apperr.KindInvalid) {
			t.Errorf("%s: %v", name, err)
		}
	}

	// Holding: one hold per update in the organization, with the reason; a second time the holds are there already.
	hold := BulkUpdatesInput{Action: BulkHold, UpdateIDs: []uuid.UUID{openssl, tzdata, openssl}, OrganizationID: f.acme, Reason: "Breaks printing"}
	out, err := f.svc.BulkUpdates(ctx, f.orgAdmin, hold)
	if err != nil || out.Succeeded != 2 || out.Failed != 0 || len(out.Results) != 2 {
		t.Fatalf("hold: %+v, %v", out, err)
	}
	if a := f.audits("patch.hold"); len(a) != 2 {
		t.Errorf("hold audits: %d", len(a))
	}
	out, err = f.svc.BulkUpdates(ctx, f.orgAdmin, hold)
	if err != nil || out.Succeeded != 0 || out.Failed != 2 || byID(t, out, openssl).OK || byID(t, out, openssl).Message == "" {
		t.Fatalf("hold again: %+v, %v", out, err)
	}
	// A technician may not, and is told so for each update.
	out, err = f.svc.BulkUpdates(ctx, f.tech, BulkUpdatesInput{Action: BulkHold, UpdateIDs: []uuid.UUID{libc6}, OrganizationID: f.acme, Reason: "x"})
	if err != nil || out.Failed != 1 || out.Succeeded != 0 {
		t.Fatalf("hold by a technician: %+v, %v", out, err)
	}
	// A reason is needed.
	out, _ = f.svc.BulkUpdates(ctx, f.orgAdmin, BulkUpdatesInput{Action: BulkHold, UpdateIDs: []uuid.UUID{libc6}, OrganizationID: f.acme})
	if out.Failed != 1 || out.Results[0].Message == "" {
		t.Errorf("hold without a reason: %+v", out)
	}

	// Releasing: what was held is released; what was not says so.
	rel := BulkUpdatesInput{Action: BulkUnhold, UpdateIDs: []uuid.UUID{openssl, libc6}, OrganizationID: f.acme}
	out, err = f.svc.BulkUpdates(ctx, f.orgAdmin, rel)
	if err != nil || out.Succeeded != 2 || byID(t, out, openssl).Message != "" || byID(t, out, libc6).Message != "It was not held." {
		t.Fatalf("release: %+v, %v", out, err)
	}
	if a := f.audits("patch.release_hold"); len(a) != 1 {
		t.Errorf("release audits: %d", len(a))
	}
	// A hold in another organization is not released by naming this one; one the caller may not release stays.
	globex := f.epGlobex
	f.engine.AddHold(tzdata, &globex, "Automatic", "3 of 4 installs failed")
	out, err = f.svc.BulkUpdates(ctx, f.orgAdmin, BulkUpdatesInput{Action: BulkUnhold, UpdateIDs: []uuid.UUID{tzdata}, OrganizationID: f.globex})
	if err != nil || out.Succeeded != 1 || out.Results[0].Message != "It was not held." {
		t.Errorf("release in another organization: %+v, %v", out, err)
	}
	// With no organization named, everything the caller may release goes.
	out, err = f.svc.BulkUpdates(ctx, f.orgAdmin, BulkUpdatesInput{Action: BulkUnhold, UpdateIDs: []uuid.UUID{tzdata}})
	if err != nil || out.Succeeded != 1 || out.Results[0].Message != "" {
		t.Errorf("release with no organization: %+v, %v", out, err)
	}

	// Removing: on the devices named, with the count in the note; a reason that is too long fails that update only.
	out, err = f.svc.BulkUpdates(ctx, f.tech, BulkUpdatesInput{Action: BulkRemove, UpdateIDs: []uuid.UUID{libc6}, All: true, Block: true, Reason: "Breaks printing"})
	if err != nil || out.Succeeded != 1 || !strings.HasPrefix(out.Results[0].Message, "Removal started on 1 device(s); 1 did not start") {
		t.Fatalf("remove: %+v, %v", out, err)
	}
	out, err = f.svc.BulkUpdates(ctx, f.tech, BulkUpdatesInput{Action: BulkRemove, UpdateIDs: []uuid.UUID{libc6}, All: true, Block: true, Reason: strings.Repeat("x", 501)})
	if err != nil || out.Failed != 1 || out.Succeeded != 0 {
		t.Errorf("remove with a reason that is too long: %+v, %v", out, err)
	}
	if a := f.audits("patch.remove_update"); len(a) != 1 {
		t.Errorf("removal audits: %d", len(a))
	}
}

// TestBulkTag: tags given and taken on many devices at once keep each device's other own tags, leave inherited
// ones alone, and report each device.
func TestBulkTag(t *testing.T) {
	f := newFleetFixture(t)
	ctx := f.ctx
	ring := f.engine.AddTag("Ring 1", "blue", 10)
	servers := f.engine.AddTag("Servers", "red", 20)
	pilot := f.engine.AddTag("Pilot", "green", 30)

	many := make([]uuid.UUID, maxBulkTagDevices+1)
	for i := range many {
		many[i] = uuid.New()
	}
	for name, in := range map[string]BulkTagInput{
		"no devices":         {AddTags: []uuid.UUID{ring}},
		"too many devices":   {DeviceIDs: many, AddTags: []uuid.UUID{ring}},
		"no tags":            {DeviceIDs: []uuid.UUID{f.web}},
		"a tag both ways":    {DeviceIDs: []uuid.UUID{f.web}, AddTags: []uuid.UUID{ring}, RemoveTags: []uuid.UUID{ring}},
		"no devices at all":  {},
		"duplicates, no tag": {DeviceIDs: []uuid.UUID{f.web, f.web}},
	} {
		if _, err := f.svc.BulkTag(ctx, f.admin, in); !isKind(err, apperr.KindInvalid) {
			t.Errorf("%s: %v", name, err)
		}
	}

	// Give a tag to two devices; one of them has another of its own already.
	if _, err := f.svc.SetTags(ctx, f.admin, LevelDevice, f.dbHost, []uuid.UUID{servers}); err != nil {
		t.Fatal(err)
	}
	out, err := f.svc.BulkTag(ctx, f.admin, BulkTagInput{DeviceIDs: []uuid.UUID{f.web, f.dbHost, f.web}, AddTags: []uuid.UUID{ring, ring}})
	if err != nil || out.Succeeded != 2 || out.Failed != 0 || len(out.Results) != 2 {
		t.Fatalf("give: %+v, %v", out, err)
	}
	if got := f.engine.TagsOf(f.eWeb.ID); !slices.Equal(got, []uuid.UUID{ring}) {
		t.Errorf("web-01's tags: %v", got)
	}
	if got := f.engine.TagsOf(f.eDB.ID); len(got) != 2 || !slices.Contains(got, ring) || !slices.Contains(got, servers) {
		t.Errorf("db-01's own tag was lost: %v", got)
	}

	// Take one and give another in the same request.
	out, err = f.svc.BulkTag(ctx, f.admin, BulkTagInput{DeviceIDs: []uuid.UUID{f.web, f.dbHost}, AddTags: []uuid.UUID{pilot}, RemoveTags: []uuid.UUID{ring}})
	if err != nil || out.Succeeded != 2 {
		t.Fatalf("give and take: %+v, %v", out, err)
	}
	if got := f.engine.TagsOf(f.eWeb.ID); !slices.Equal(got, []uuid.UUID{pilot}) {
		t.Errorf("web-01's tags: %v", got)
	}
	if got := f.engine.TagsOf(f.eDB.ID); len(got) != 2 || !slices.Contains(got, pilot) || !slices.Contains(got, servers) || slices.Contains(got, ring) {
		t.Errorf("db-01's tags: %v", got)
	}

	// A device that does not exist, a device in another organization, and a person who may not assign each fail alone.
	plant, _ := f.linkedDevice(f.engine, f.globex, f.plant, "PLANT-02")
	out, err = f.svc.BulkTag(ctx, f.orgAdmin, BulkTagInput{DeviceIDs: []uuid.UUID{f.web, uuid.New(), plant}, AddTags: []uuid.UUID{ring}})
	if err != nil || len(out.Results) != 3 || out.Succeeded+out.Failed != 3 || out.Failed < 2 {
		t.Fatalf("mixed: %+v, %v", out, err)
	}
	if r := byID(t, out, plant); r.OK || r.Message == "" {
		t.Errorf("another organization's device: %+v", r)
	}
	out, err = f.svc.BulkTag(ctx, f.tech, BulkTagInput{DeviceIDs: []uuid.UUID{f.web, f.dbHost}, AddTags: []uuid.UUID{ring}})
	if err != nil || out.Failed != 2 || out.Succeeded != 0 {
		t.Errorf("a technician assigns: %+v, %v", out, err)
	}
}

// TestRemoveAndHold: removing an update with Hold holds it in the organization first, as one step; a hold that is
// there already is kept; a hold the caller may not make stops the removal before it starts.
func TestRemoveAndHold(t *testing.T) {
	f := newFleetFixture(t)
	ctx := f.ctx
	uninstall := "/api/v1/updates/" + libc6.String() + "/uninstall"
	in := FleetActionInput{DeviceIDs: []uuid.UUID{f.web}, Hold: true, OrganizationID: f.acme, Reason: "Breaks printing"}

	// The organization is needed for a hold; nothing is removed without it.
	_, err := f.svc.RemoveUpdateFromDevices(ctx, f.orgAdmin, libc6, FleetActionInput{DeviceIDs: []uuid.UUID{f.web}, Hold: true, Reason: "Breaks printing"})
	wantField(t, err, "organizationId", "Choose the organization")
	// A reason is needed for the hold.
	_, err = f.svc.RemoveUpdateFromDevices(ctx, f.orgAdmin, libc6, FleetActionInput{DeviceIDs: []uuid.UUID{f.web}, Hold: true, OrganizationID: f.acme})
	wantField(t, err, "reason", "Say why")
	// A technician may remove, not hold: nothing is removed.
	_, err = f.svc.RemoveUpdateFromDevices(ctx, f.tech, libc6, in)
	wantErr(t, err, apperr.KindForbidden, "")
	if n := len(f.engine.RequestsTo("POST", uninstall)); n != 0 {
		t.Fatalf("a refused hold still removed: %d requests", n)
	}

	res, err := f.svc.RemoveUpdateFromDevices(ctx, f.orgAdmin, libc6, in)
	if err != nil || res.Succeeded != 1 {
		t.Fatalf("remove and hold: %+v, %v", res, err)
	}
	if a := f.audits("patch.hold"); len(a) != 1 || a[0].Details["reason"] != "Breaks printing" {
		t.Fatalf("hold audit: %+v", a)
	}
	if a := f.audits("patch.remove_update"); len(a) != 1 || a[0].Details["hold"] != true {
		t.Fatalf("removal audit: %+v", a)
	}
	if h := f.engine.Holds(); len(h) != 1 {
		t.Fatalf("holds: %+v", h)
	}
	// Again: the hold stays, the removal goes ahead.
	res, err = f.svc.RemoveUpdateFromDevices(ctx, f.orgAdmin, libc6, in)
	if err != nil || res.Succeeded != 1 || len(f.engine.Holds()) != 1 {
		t.Fatalf("remove and hold again: %+v, %v, %d holds", res, err, len(f.engine.Holds()))
	}
}
