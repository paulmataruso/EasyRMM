package grouppolicy

import (
	"context"
	"strings"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/admx"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// polFor reads a GPO's registry policy for a page that shows state; no GPO, or none read yet, is no state (nil), never an error.
func (s *Service) polFor(ctx context.Context, c access.Caller, device uuid.UUID, gpo string) *PolSet {
	if _, err := uuid.Parse(gpo); err != nil && gpo != LocalGPO {
		return nil
	}
	set, err := s.PolOf(ctx, c, device, strings.ToLower(gpo))
	if err != nil {
		return nil
	}
	return set
}

// AdmxTree is the category tree of the loaded templates.
func (s *Service) AdmxTree(ctx context.Context, c access.Caller, device uuid.UUID) ([]TreeNode, error) {
	cat, _, err := s.Catalogue(ctx, c, device)
	if err != nil {
		return nil, err
	}
	return Tree(cat), nil
}

// AdmxPolicies lists or searches the settings.
func (s *Service) AdmxPolicies(ctx context.Context, c access.Caller, device uuid.UUID, q, category, class, gpo, scope string, configured bool, offset, limit int) (*PolicyList, error) {
	cat, _, err := s.Catalogue(ctx, c, device)
	if err != nil {
		return nil, err
	}
	if scope != admx.ScopeUser {
		scope = admx.ScopeComputer
	}
	if limit < 1 || limit > 100 {
		limit = 50
	}
	if offset < 0 {
		offset = 0
	}
	set := s.polFor(ctx, c, device, gpo)
	if configured && set == nil {
		return nil, apperr.Conflict("not_read", "Read this GPO's registry policy first.")
	}
	out := ListPolicies(cat, q, category, class, set, scope, configured, offset, limit)
	return &out, nil
}

// AdmxPolicy returns one setting with its state in the GPO.
func (s *Service) AdmxPolicy(ctx context.Context, c access.Caller, device uuid.UUID, id, gpo string) (*PolicyDetail, error) {
	cat, _, err := s.Catalogue(ctx, c, device)
	if err != nil {
		return nil, err
	}
	p, ok := cat.Policy(id)
	if !ok {
		return nil, apperr.NotFound()
	}
	d := &PolicyDetail{Policy: p, Path: cat.Path(p.Category)}
	if set := s.polFor(ctx, c, device, gpo); set != nil {
		if p.Class != "User" {
			st := p.StateOf(set.Computer)
			d.Computer = &st
		}
		if p.Class != "Machine" {
			st := p.StateOf(set.User)
			d.User = &st
		}
	}
	return d, nil
}

// ExtraRow is a registry policy value no loaded template describes.
type ExtraRow struct {
	Key       string `json:"key"`
	ValueName string `json:"valueName"`
	Type      string `json:"type"`
	Value     string `json:"value"`
}

// AdmxExtra lists the registry policy values of a GPO that no template describes.
func (s *Service) AdmxExtra(ctx context.Context, c access.Caller, device uuid.UUID, gpo, scope string) ([]ExtraRow, error) {
	cat, _, err := s.Catalogue(ctx, c, device)
	if err != nil {
		return nil, err
	}
	set, err := s.PolOf(ctx, c, device, strings.ToLower(gpo))
	if err != nil {
		return nil, err
	}
	ents := set.Computer
	if scope == admx.ScopeUser {
		ents = set.User
	}
	out := []ExtraRow{}
	for _, e := range ExtraEntries(cat, ents, 300) {
		v := e.Text()
		if len(v) > 500 {
			v = v[:500]
		}
		out = append(out, ExtraRow{Key: e.Key, ValueName: e.Value, Type: admx.TypeName(e.Type), Value: v})
	}
	return out, nil
}
