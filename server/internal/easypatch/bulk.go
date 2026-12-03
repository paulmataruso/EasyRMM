package easypatch

import (
	"context"
	"fmt"
	"slices"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Bulk actions on many updates, and on many devices' tags, at once. Each goes
// through the single action it repeats, so permissions, scope and the audit
// record (one per update or device) are those of the single action; a
// failure is said per item and does not stop the others.

// maxBulkUpdates and maxBulkTagDevices bound one request.
const (
	maxBulkUpdates    = 100
	maxBulkTagDevices = 500
)

// Bulk update actions.
const (
	BulkHold   = "hold"
	BulkUnhold = "unhold"
	BulkRemove = "remove"
)

// BulkUpdatesInput holds, releases or removes many updates. Hold and unhold
// act in OrganizationID, or everywhere when empty (super administrators);
// remove acts on the devices FleetActionInput names, with Block also
// excluding the update there.
type BulkUpdatesInput struct {
	Action         string      `json:"action"`
	UpdateIDs      []uuid.UUID `json:"updateIds"`
	OrganizationID uuid.UUID   `json:"organizationId"`
	Reason         string      `json:"reason"`
	DeviceIDs      []uuid.UUID `json:"deviceIds"`
	All            bool        `json:"all"`
	SiteID         uuid.UUID   `json:"siteId"`
	Block          bool        `json:"block"`
	Hold           bool        `json:"hold"`
}

// BulkChange is the outcome for one update or device.
type BulkChange struct {
	ID      uuid.UUID `json:"id"`
	OK      bool      `json:"ok"`
	Message string    `json:"message,omitempty"`
}

// BulkOutcome sums up a bulk action.
type BulkOutcome struct {
	Succeeded int          `json:"succeeded"`
	Failed    int          `json:"failed"`
	Results   []BulkChange `json:"results"`
}

func (o *BulkOutcome) add(id uuid.UUID, err error, note string) {
	it := BulkChange{ID: id, OK: err == nil, Message: note}
	if err != nil {
		it.Message = message(err)
		o.Failed++
	} else {
		o.Succeeded++
	}
	o.Results = append(o.Results, it)
}

func (in *BulkUpdatesInput) check() error {
	in.UpdateIDs = dedupe(in.UpdateIDs)
	switch {
	case !slices.Contains([]string{BulkHold, BulkUnhold, BulkRemove}, in.Action):
		return apperr.Invalid("action", "Choose hold, unhold or remove.")
	case len(in.UpdateIDs) == 0:
		return apperr.Invalid("updateIds", "Choose at least one update.")
	case len(in.UpdateIDs) > maxBulkUpdates:
		return apperr.Invalid("updateIds", fmt.Sprintf("Choose at most %d updates.", maxBulkUpdates))
	}
	return nil
}

// BulkUpdates holds, releases or removes the chosen updates.
func (s *Service) BulkUpdates(ctx context.Context, c access.Caller, in BulkUpdatesInput) (BulkOutcome, error) {
	if err := in.check(); err != nil {
		return BulkOutcome{}, err
	}
	out := BulkOutcome{Results: []BulkChange{}}
	for _, guid := range in.UpdateIDs {
		switch in.Action {
		case BulkHold:
			_, err := s.HoldUpdate(ctx, c, guid, HoldInput{OrganizationID: in.OrganizationID, Reason: in.Reason})
			out.add(guid, err, "")
		case BulkUnhold:
			n, err := s.releaseHolds(ctx, c, guid, in.OrganizationID)
			note := ""
			if err == nil && n == 0 {
				note = "It was not held."
			}
			out.add(guid, err, note)
		case BulkRemove:
			res, err := s.RemoveUpdateFromDevices(ctx, c, guid, FleetActionInput{
				DeviceIDs: in.DeviceIDs, All: in.All, OrganizationID: in.OrganizationID, SiteID: in.SiteID, Block: in.Block, Hold: in.Hold, Reason: in.Reason,
			})
			note := ""
			if err == nil {
				note = fmt.Sprintf("Removal started on %d device(s); %d did not start.", res.Succeeded, res.Failed)
			}
			out.add(guid, err, note)
		}
	}
	return out, nil
}

// releaseHolds releases an update's active holds the caller may release, in
// one organization when given, and says how many.
func (s *Service) releaseHolds(ctx context.Context, c access.Caller, guid, org uuid.UUID) (int, error) {
	_, cl, err := s.operable(ctx)
	if err != nil {
		return 0, err
	}
	linked, err := s.linkedOrgs(ctx, c)
	if err != nil {
		return 0, err
	}
	orgs := make([]uuid.UUID, 0, len(linked))
	for ep := range linked {
		orgs = append(orgs, ep)
	}
	holds, err := cl.Holds(s.as(ctx, c, RoleReadOnly, orgs...), guid)
	if err != nil {
		s.noteError(err)
		return 0, epError(err)
	}
	n := 0
	for _, v := range s.holdViews(c, holds, linked) {
		if !v.CanRelease || (org != uuid.Nil && (v.OrganizationID == nil || *v.OrganizationID != org)) {
			continue
		}
		if _, err := s.ReleaseHold(ctx, c, guid, v.ID); err != nil {
			return n, err
		}
		n++
	}
	return n, nil
}

// BulkTagInput gives and takes tags (by ID) on many devices. Tags a device
// has through its site or organization are not changed here.
type BulkTagInput struct {
	DeviceIDs  []uuid.UUID `json:"deviceIds"`
	AddTags    []uuid.UUID `json:"addTags"`
	RemoveTags []uuid.UUID `json:"removeTags"`
}

func (in *BulkTagInput) check() error {
	in.DeviceIDs, in.AddTags, in.RemoveTags = dedupe(in.DeviceIDs), dedupe(in.AddTags), dedupe(in.RemoveTags)
	switch {
	case len(in.DeviceIDs) == 0:
		return apperr.Invalid("deviceIds", "Choose at least one device.")
	case len(in.DeviceIDs) > maxBulkTagDevices:
		return apperr.Invalid("deviceIds", fmt.Sprintf("Choose at most %d devices.", maxBulkTagDevices))
	case len(in.AddTags)+len(in.RemoveTags) == 0:
		return apperr.Invalid("addTags", "Choose a tag to give or to take.")
	case slices.ContainsFunc(in.AddTags, func(id uuid.UUID) bool { return slices.Contains(in.RemoveTags, id) }):
		return apperr.Invalid("removeTags", "A tag cannot be both given and taken.")
	}
	return nil
}

// BulkTag gives and takes tags on each chosen device, keeping its other own
// tags; each change is audited like a single device's.
func (s *Service) BulkTag(ctx context.Context, c access.Caller, in BulkTagInput) (BulkOutcome, error) {
	if err := in.check(); err != nil {
		return BulkOutcome{}, err
	}
	out := BulkOutcome{Results: []BulkChange{}}
	for _, id := range in.DeviceIDs {
		out.add(id, s.tagDevice(ctx, c, id, in), "")
	}
	return out, nil
}

func (s *Service) tagDevice(ctx context.Context, c access.Caller, id uuid.UUID, in BulkTagInput) error {
	cur, err := s.AssignedTags(ctx, c, LevelDevice, id)
	if err != nil {
		return err
	}
	if !cur.CanAssign {
		return apperr.Forbidden()
	}
	want := []uuid.UUID{}
	for _, t := range cur.Tags {
		if t.InheritedFrom == "" && !slices.Contains(in.RemoveTags, t.ID) {
			want = append(want, t.ID)
		}
	}
	for _, t := range in.AddTags {
		if !slices.Contains(want, t) {
			want = append(want, t)
		}
	}
	_, err = s.SetTags(ctx, c, LevelDevice, id, want)
	return err
}
