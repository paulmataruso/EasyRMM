// Package wallpaper keeps the session wallpaper's designs and which one each
// organization uses (ADR-0142). The designs are the instance's: listing and
// changing them, and choosing one for an organization, need settings.manage,
// because an organization's administrators may be the client's own people and
// design names tell of other clients. An organization's administrator reads
// only the name of the design their own organization uses.
package wallpaper

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Builtin is the id of the built-in design, which cannot be changed.
const Builtin = "builtin"

// FollowDefault is an organization's choice of whatever the default is.
const FollowDefault = "default"

// Limits of the library.
const (
	maxDesigns = 100
	maxAssets  = 30
)

// Service keeps the designs.
type Service struct {
	db    *database.DB
	audit *audit.Logger
}

// New builds the service.
func New(db *database.DB, auditLog *audit.Logger) *Service {
	return &Service{db: db, audit: auditLog}
}

// Summary is one design in the list.
type Summary struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

// Design is one design whole.
type Design struct {
	Summary
	Document *wallpaperdesign.Design `json:"document"`
}

// Organization is one organization's wallpaper.
type Organization struct {
	ID   uuid.UUID `json:"id"`
	Name string    `json:"name"`
	// Show is the organization's switch (ADR-0111 D8).
	Show bool `json:"show"`
	// Design is FollowDefault, Builtin or a design's id.
	Design string `json:"design"`
}

// Overview is the settings page.
type Overview struct {
	Designs []Summary `json:"designs"`
	// Default is the design of organizations without one: Builtin or an id.
	Default       string         `json:"default"`
	Organizations []Organization `json:"organizations"`
}

func mayEdit(c access.Caller) error { return c.RequireGlobal(rbac.PermSettingsManage) }

func builtin() *Design {
	return &Design{Summary: Summary{ID: Builtin, Name: "EasyRMM default"}, Document: wallpaperdesign.Default()}
}

// Overview lists the designs and the organizations.
func (s *Service) Overview(ctx context.Context, c access.Caller) (*Overview, error) {
	if err := mayEdit(c); err != nil {
		return nil, err
	}
	out := &Overview{Designs: []Summary{builtin().Summary}, Default: Builtin, Organizations: []Organization{}}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id::text, name FROM wallpaper_designs ORDER BY lower(name), id`)
		if err != nil {
			return err
		}
		more, err := pgx.CollectRows(rows, pgx.RowToStructByPos[Summary])
		if err != nil {
			return err
		}
		out.Designs = append(out.Designs, more...)
		err = tx.QueryRow(ctx, `SELECT coalesce(default_design_id::text, $1) FROM wallpaper_settings`, Builtin).Scan(&out.Default)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT o.id, o.name, o.session_wallpaper,
				CASE WHEN a.organization_id IS NULL THEN $1 ELSE coalesce(a.design_id::text, $2) END
			FROM organizations o LEFT JOIN wallpaper_assignments a ON a.organization_id = o.id
			ORDER BY lower(o.name), o.id LIMIT 5000`, FollowDefault, Builtin)
		if err != nil {
			return err
		}
		out.Organizations, err = pgx.CollectRows(rows, pgx.RowToStructByPos[Organization])
		return err
	})
	return out, err
}

// Get reads one design.
func (s *Service) Get(ctx context.Context, c access.Caller, id string) (*Design, error) {
	if err := mayEdit(c); err != nil {
		return nil, err
	}
	if id == Builtin {
		return builtin(), nil
	}
	uid, err := uuid.Parse(id)
	if err != nil {
		return nil, apperr.NotFound()
	}
	var out *Design
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		out, err = read(ctx, tx, uid, "")
		return err
	})
	return out, err
}

func read(ctx context.Context, tx pgx.Tx, id uuid.UUID, lock string) (*Design, error) {
	d := &Design{Summary: Summary{ID: id.String()}, Document: &wallpaperdesign.Design{}}
	var doc string
	err := tx.QueryRow(ctx, `SELECT name, document FROM wallpaper_designs WHERE id = $1`+lock, id).Scan(&d.Name, &doc)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	return d, json.Unmarshal([]byte(doc), d.Document)
}

func cleanName(name string) (string, error) {
	name = strings.TrimSpace(name)
	if name == "" || utf8.RuneCountInString(name) > 100 || strings.EqualFold(name, builtin().Name) {
		return "", apperr.Invalid("name", "Enter a name of up to 100 characters that is not the built-in design's.")
	}
	return name, nil
}

func nameTaken(err error) error {
	if database.IsUniqueViolation(err) {
		return apperr.Invalid("name", "A design with this name already exists.")
	}
	return err
}

// encode checks a document and gives the bytes agents are served.
func encode(d *wallpaperdesign.Design) ([]byte, error) {
	if d == nil {
		return nil, apperr.Invalid("document", "Send the design.")
	}
	if err := d.Validate(); err != nil {
		return nil, apperr.Invalid("document", sentence(err))
	}
	b, err := json.Marshal(d)
	if err != nil {
		return nil, err
	}
	if len(b) > wallpaperdesign.MaxDocument {
		return nil, apperr.Invalid("document", "The design is too large.")
	}
	return b, nil
}

func sentence(err error) string {
	m := err.Error()
	return strings.ToUpper(m[:1]) + m[1:] + "."
}

func (s *Service) record(ctx context.Context, tx pgx.Tx, c access.Caller, action string, id, name string, details map[string]any) error {
	if details == nil {
		details = map[string]any{}
	}
	details["name"] = name
	return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success,
		TargetType: "wallpaper_design", TargetID: id, Details: details})
}

// Create makes a design as a copy of another one, or of the built-in design.
func (s *Service) Create(ctx context.Context, c access.Caller, name, copyOf string) (*Design, error) {
	if err := mayEdit(c); err != nil {
		return nil, err
	}
	name, err := cleanName(name)
	if err != nil {
		return nil, err
	}
	if copyOf == "" {
		copyOf = Builtin
	}
	var from uuid.UUID
	if copyOf != Builtin {
		if from, err = uuid.Parse(copyOf); err != nil {
			return nil, apperr.NotFound()
		}
	}
	id, err := uuid.NewV7()
	if err != nil {
		return nil, err
	}
	out := &Design{Summary: Summary{ID: id.String(), Name: name}, Document: wallpaperdesign.Default()}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM wallpaper_designs`).Scan(&n); err != nil {
			return err
		}
		if n >= maxDesigns {
			return apperr.Conflict("too_many_designs", "Delete a design first: there are already 100.")
		}
		if copyOf != Builtin {
			src, err := read(ctx, tx, from, " FOR SHARE")
			if err != nil {
				return err
			}
			out.Document = src.Document
		}
		b, err := encode(out.Document)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO wallpaper_designs (id, name, document, hash) VALUES ($1, $2, $3, $4)`,
			id, name, string(b), wallpaperdesign.Hash(b)); err != nil {
			return nameTaken(err)
		}
		if copyOf != Builtin {
			if _, err := tx.Exec(ctx, `INSERT INTO wallpaper_assets (design_id, sha256, content_type, width, height, data)
				SELECT $1, sha256, content_type, width, height, data FROM wallpaper_assets WHERE design_id = $2`, id, from); err != nil {
				return err
			}
		}
		return s.record(ctx, tx, c, "wallpaper.design_create", id.String(), name, map[string]any{"copyOf": copyOf})
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// Update replaces a design's name and document.
func (s *Service) Update(ctx context.Context, c access.Caller, id uuid.UUID, name string, doc *wallpaperdesign.Design) (*Design, error) {
	if err := mayEdit(c); err != nil {
		return nil, err
	}
	name, err := cleanName(name)
	if err != nil {
		return nil, err
	}
	b, err := encode(doc)
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := read(ctx, tx, id, " FOR UPDATE"); err != nil {
			return err
		}
		used := doc.Assets()
		if used == nil {
			used = []string{}
		}
		var have int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM wallpaper_assets WHERE design_id = $1 AND sha256 = ANY ($2)`, id, used).Scan(&have); err != nil {
			return err
		}
		if have != len(used) {
			return apperr.Invalid("document", "A picture of this design is no longer stored. Upload it again.")
		}
		// Pictures the design dropped are kept for a day, so that an undo
		// after saving still finds them.
		if _, err := tx.Exec(ctx, `DELETE FROM wallpaper_assets WHERE design_id = $1 AND NOT sha256 = ANY ($2) AND created_at < now() - interval '1 day'`, id, used); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE wallpaper_designs SET name = $2, document = $3, hash = $4, updated_at = now() WHERE id = $1`,
			id, name, string(b), wallpaperdesign.Hash(b)); err != nil {
			return nameTaken(err)
		}
		return s.record(ctx, tx, c, "wallpaper.design_update", id.String(), name, map[string]any{"hash": wallpaperdesign.Hash(b)})
	})
	if err != nil {
		return nil, err
	}
	return &Design{Summary: Summary{ID: id.String(), Name: name}, Document: doc}, nil
}

// Delete removes a design. Organizations that used it follow the default
// again, and a default that was it becomes the built-in design.
func (s *Service) Delete(ctx context.Context, c access.Caller, id uuid.UUID) error {
	if err := mayEdit(c); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var name string
		err := tx.QueryRow(ctx, `DELETE FROM wallpaper_designs WHERE id = $1 RETURNING name`, id).Scan(&name)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		return s.record(ctx, tx, c, "wallpaper.design_delete", id.String(), name, nil)
	})
}

// designRef reads a choice that names a design: nil for the built-in one.
func designRef(ctx context.Context, tx pgx.Tx, choice string) (id *uuid.UUID, name string, err error) {
	if choice == Builtin {
		return nil, builtin().Name, nil
	}
	uid, err := uuid.Parse(choice)
	if err == nil {
		err = tx.QueryRow(ctx, `SELECT name FROM wallpaper_designs WHERE id = $1`, uid).Scan(&name)
	}
	if err != nil {
		return nil, "", apperr.Invalid("design", "Choose a design from the list.")
	}
	return &uid, name, nil
}

// SetDefault chooses the design of organizations without one of their own.
func (s *Service) SetDefault(ctx context.Context, c access.Caller, choice string) error {
	if err := mayEdit(c); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		id, name, err := designRef(ctx, tx, choice)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO wallpaper_settings (default_design_id) VALUES ($1)
			ON CONFLICT (one) DO UPDATE SET default_design_id = $1`, id); err != nil {
			return err
		}
		return s.record(ctx, tx, c, "wallpaper.default_set", choice, name, nil)
	})
}

// Assignment changes one organization's wallpaper; a nil value is left.
type Assignment struct {
	Design *string `json:"design"`
	Show   *bool   `json:"show"`
}

// Shown is what one organization's computers show: all that its own
// administrator is told.
type Shown struct {
	Design string `json:"design"`
	Show   bool   `json:"show"`
}

// visible refuses an organization the caller cannot see as one that does not
// exist.
func (s *Service) visible(ctx context.Context, c access.Caller, org uuid.UUID) error {
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var one int
		return tx.QueryRow(ctx, `SELECT 1 FROM organizations WHERE id = $1`, org).Scan(&one)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return apperr.NotFound()
	}
	return err
}

// Current names the design an organization's computers show, for its
// administrator (org.manage) or a settings manager.
func (s *Service) Current(ctx context.Context, c access.Caller, org uuid.UUID) (*Shown, error) {
	if err := s.visible(ctx, c, org); err != nil {
		return nil, err
	}
	if !c.CanGlobal(rbac.PermSettingsManage) {
		if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
			return nil, err
		}
	}
	out := &Shown{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT o.session_wallpaper, coalesce(d.name, $2)
			FROM organizations o
			LEFT JOIN wallpaper_assignments a ON a.organization_id = o.id
			LEFT JOIN wallpaper_settings s ON true
			LEFT JOIN wallpaper_designs d ON d.id = CASE WHEN a.organization_id IS NULL THEN s.default_design_id ELSE a.design_id END
			WHERE o.id = $1`, org, builtin().Name).Scan(&out.Show, &out.Design)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	return out, nil
}

// Assign sets an organization's design and switch.
func (s *Service) Assign(ctx context.Context, c access.Caller, org uuid.UUID, in Assignment) error {
	if err := mayEdit(c); err != nil {
		return err
	}
	if err := s.visible(ctx, c, org); err != nil {
		return err
	}
	details := map[string]any{}
	var id *uuid.UUID
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if in.Design != nil {
			details["design"] = *in.Design
			if *in.Design == FollowDefault {
				if _, err := tx.Exec(ctx, `DELETE FROM wallpaper_assignments WHERE organization_id = $1`, org); err != nil {
					return err
				}
			} else {
				var name string
				var err error
				if id, name, err = designRef(ctx, tx, *in.Design); err != nil {
					return err
				}
				details["designName"] = name
				if _, err := tx.Exec(ctx, `INSERT INTO wallpaper_assignments (organization_id, design_id) VALUES ($1, $2)
					ON CONFLICT (organization_id) DO UPDATE SET design_id = $2`, org, id); err != nil {
					return err
				}
			}
		}
		if in.Show != nil {
			details["sessionWallpaper"] = *in.Show
			if _, err := tx.Exec(ctx, `UPDATE organizations SET session_wallpaper = $2 WHERE id = $1`, org, *in.Show); err != nil {
				return err
			}
		}
		if len(details) == 0 {
			return apperr.Invalid("design", "There is nothing to change.")
		}
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "wallpaper.assign", Outcome: audit.Success,
			OrganizationID: org, TargetType: "organization", TargetID: org.String(), Details: details}); err != nil {
			return fmt.Errorf("auditing: %w", err)
		}
		return nil
	})
}
