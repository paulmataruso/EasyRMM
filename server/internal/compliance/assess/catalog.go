package assess

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess/oscal"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ExportCatalog writes a framework the console carries as an OSCAL catalog (ADR-0078, section 12). Only
// frameworks of public-domain content that EasyRMM ships are exported: a framework held for review, one of
// our own indicative views and one a customer installed are not, since a catalog says it is the framework's
// own text. It needs compliance.export in the organization, and the file's SHA-256 goes to the audit log.
func (s *Service) ExportCatalog(ctx context.Context, c access.Caller, org uuid.UUID, key string) (*File, error) {
	return s.exportFramework(ctx, c, org, key, "oscal-catalog", "catalog", oscal.Catalog)
}

// ExportProfile writes the OSCAL profile of a framework (the requirements that apply, chosen from the framework's
// catalog, which is exported next to it). The same frameworks and the same permission as the catalog.
func (s *Service) ExportProfile(ctx context.Context, c access.Caller, org uuid.UUID, key string) (*File, error) {
	return s.exportFramework(ctx, c, org, key, "oscal-profile", "profile", oscal.Profile)
}

func (s *Service) exportFramework(ctx context.Context, c access.Caller, org uuid.UUID, key, format, ext string, write func(oscal.CatalogInput) ([]byte, error)) (*File, error) {
	if err := need(c, rbac.PermComplianceExport, org); err != nil {
		return nil, err
	}
	var f *File
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		in := oscal.CatalogInput{Key: key, Generated: s.now()}
		var textPolicy, origin, packVersion, review string
		var class compliance.Class
		err := tx.QueryRow(ctx, `SELECT f.version, f.title, f.publisher, f.licence_class, f.text_policy, p.origin, p.version, p.review_state
			FROM compliance_frameworks f JOIN compliance_packs p ON p.id = f.pack_id WHERE f.key = $1`, key).
			Scan(&in.Version, &in.Title, &in.Publisher, &class, &textPolicy, &origin, &packVersion, &review)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if origin != "builtin" || class != compliance.ClassPublicDomain || review == compliance.ReviewNeeded {
			return apperr.Conflict("not_a_catalog", "Only the frameworks of public documents that EasyRMM ships can be exported as OSCAL.")
		}
		rows, err := tx.Query(ctx, `SELECT req_id, title_own, coalesce(text_full, ''), flags FROM compliance_requirements
			WHERE framework_key = $1 AND framework_version = $2`, key, in.Version)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var q oscal.CatalogRequirement
			var flags []byte
			if err := rows.Scan(&q.ID, &q.Title, &q.Text, &flags); err != nil {
				return err
			}
			var fl map[string]any
			_ = json.Unmarshal(flags, &fl)
			if l1, ok := fl["l1"].(bool); ok {
				q.Level = "2"
				if l1 {
					q.Level = "1"
				}
			}
			for _, k := range []string{"family", "series", "category"} {
				if g, ok := fl[k].(string); ok && g != "" {
					q.Group = g
					q.GroupTitle, _ = fl[k+"_title"].(string)
					break
				}
			}
			in.Requirements = append(in.Requirements, q)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		rows.Close()
		orows, err := tx.Query(ctx, `SELECT req_id, obj_id, coalesce(text, '') FROM compliance_objectives WHERE framework_key = $1 AND framework_version = $2`, key, in.Version)
		if err != nil {
			return err
		}
		defer orows.Close()
		for orows.Next() {
			var o oscal.CatalogObjective
			if err := orows.Scan(&o.ReqID, &o.ObjID, &o.Text); err != nil {
				return err
			}
			in.Objectives = append(in.Objectives, o)
		}
		if err := orows.Err(); err != nil {
			return err
		}
		sort.SliceStable(in.Requirements, func(i, j int) bool { return natLess(in.Requirements[i].ID, in.Requirements[j].ID) })
		in.Note = fmt.Sprintf("Written by EasyRMM from its %s content, version %s (%s). %s", in.Title, packVersion, in.Publisher, catalogNote(textPolicy))
		body, err := write(in)
		if err != nil {
			return apperr.Conflict("empty_catalog", "The framework has no requirements to export.")
		}
		h := sha256.Sum256(body)
		f = &File{Name: fmt.Sprintf("%s-%s.%s.oscal.json", key, in.Version, ext), ContentType: "application/json", Body: body, SHA256: hex.EncodeToString(h[:])}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "compliance.export", OrganizationID: org, TargetType: "compliance_framework", TargetID: key,
			Outcome: audit.Success, Details: map[string]any{"format": format, "framework": key, "version": in.Version, "sha256": f.SHA256, "size": len(body)}})
	})
	return f, err
}

func catalogNote(textPolicy string) string {
	if textPolicy == "full" {
		return "The requirement text is the publisher's, a work of the U.S. government; the short titles are EasyRMM's."
	}
	return "Requirement ids are the publisher's; the titles are NIST's or EasyRMM's own short wording."
}

// natLess orders ids the way a person reads them: "3.1.2" before "3.1.10", "AC-2" before "AC-17".
func natLess(a, b string) bool {
	for a != "" && b != "" {
		na, ra := chunk(a)
		nb, rb := chunk(b)
		if na != nb {
			if isDigits(na) && isDigits(nb) {
				if len(na) != len(nb) {
					return len(na) < len(nb)
				}
			}
			return na < nb
		}
		a, b = ra, rb
	}
	return len(a) < len(b)
}

func isDigits(s string) bool { return s != "" && s[0] >= '0' && s[0] <= '9' }

// chunk splits off the leading run of digits, or of non-digits.
func chunk(s string) (head, rest string) {
	i := 1
	for i < len(s) && (s[i] >= '0' && s[i] <= '9') == (s[0] >= '0' && s[0] <= '9') {
		i++
	}
	return s[:i], s[i:]
}
