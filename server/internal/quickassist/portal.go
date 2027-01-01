package quickassist

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// SettingPortal holds the Instant Support portal's configuration (ADR-0144):
// whether the public landing page is on, which organization its ad-hoc
// break-fix sessions are filed under, and the landing page's own title and
// message. It is one JSON row in settings, like the Quick Assist branding.
const SettingPortal = "quickassist.portal"

const (
	MaxPortalHeadline = 60
	MaxPortalMessage  = 300
	// The caller's self-reported identity, bounded to match the link columns.
	maxIntakeName    = 120
	maxIntakeCompany = 120
	maxIntakePhone   = 40
	maxIntakeIssue   = 1000
	// portalLinkLife is how long a portal-minted one-time link is good to enroll
	// against: the same window as the ticket it is handed out with.
	portalLinkLife = ticketLife
)

// Portal is the portal's configuration as the console reads and writes it. The
// organization name and the public URL are filled in for display only.
type Portal struct {
	Enabled          bool       `json:"enabled"`
	OrganizationID   *uuid.UUID `json:"organizationId"`
	OrganizationName string     `json:"organizationName"`
	Headline         string     `json:"headline"`
	Message          string     `json:"message"`
	URL              string     `json:"url"`
}

// PortalPatch is the change a PUT carries.
type PortalPatch struct {
	Enabled        bool       `json:"enabled"`
	OrganizationID *uuid.UUID `json:"organizationId"`
	Headline       string     `json:"headline"`
	Message        string     `json:"message"`
}

type portalRecord struct {
	Enabled        bool       `json:"enabled"`
	OrganizationID *uuid.UUID `json:"organizationId,omitempty"`
	Headline       string     `json:"headline"`
	Message        string     `json:"message"`
	UpdatedAt      time.Time  `json:"updatedAt"`
}

func loadPortal(ctx context.Context, tx pgx.Tx) (portalRecord, error) {
	var raw []byte
	err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, SettingPortal).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return portalRecord{}, nil
	}
	if err != nil {
		return portalRecord{}, err
	}
	var r portalRecord
	if json.Unmarshal(raw, &r) != nil {
		return portalRecord{}, nil //nolint:nilerr // unreadable: off by default
	}
	return r, nil
}

// PortalURL is the public address of the landing page.
func (s *Service) PortalURL() string { return s.publicURL + "/support" }

// GetPortal is the portal configuration the console shows. It needs the
// platform-wide settings permission.
func (s *Service) GetPortal(ctx context.Context, c access.Caller) (Portal, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return Portal{}, err
	}
	var out Portal
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadPortal(ctx, tx)
		if err != nil {
			return err
		}
		out = portalView(r, s.PortalURL())
		if r.OrganizationID != nil {
			_ = tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, *r.OrganizationID).Scan(&out.OrganizationName)
		}
		return nil
	})
	return out, err
}

func portalView(r portalRecord, url string) Portal {
	return Portal{Enabled: r.Enabled, OrganizationID: r.OrganizationID, Headline: r.Headline, Message: r.Message, URL: url}
}

// SetPortal changes the portal configuration as one audited change. Turning the
// portal on needs a target organization for its sessions.
func (s *Service) SetPortal(ctx context.Context, c access.Caller, p PortalPatch) (Portal, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return Portal{}, err
	}
	headline, err := CleanBrandText("headline", p.Headline, MaxPortalHeadline, false)
	if err != nil {
		return Portal{}, err
	}
	message, err := CleanBrandText("message", p.Message, MaxPortalMessage, true)
	if err != nil {
		return Portal{}, err
	}
	if p.Enabled && p.OrganizationID == nil {
		return Portal{}, apperr.Invalid("organizationId", "Choose the organization break-fix sessions are filed under.")
	}
	var by *uuid.UUID
	if c.Principal != nil {
		by = &c.Principal.UserID
	}
	var out Portal
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if p.OrganizationID != nil {
			var one int
			if err := tx.QueryRow(ctx, `SELECT 1 FROM organizations WHERE id = $1`, *p.OrganizationID).Scan(&one); err != nil {
				if errors.Is(err, pgx.ErrNoRows) {
					return apperr.Invalid("organizationId", "Choose an organization that exists.")
				}
				return err
			}
		}
		old, err := loadPortal(ctx, tx)
		if err != nil {
			return err
		}
		next := portalRecord{Enabled: p.Enabled, OrganizationID: p.OrganizationID, Headline: headline, Message: message, UpdatedAt: time.Now().UTC()}
		raw, _ := json.Marshal(next)
		if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_by) VALUES ($1, $2, $3)
			ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by`,
			SettingPortal, raw, by); err != nil {
			return err
		}
		out = portalView(next, s.PortalURL())
		if next.OrganizationID != nil {
			_ = tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, *next.OrganizationID).Scan(&out.OrganizationName)
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "quickassist.portal.update", Outcome: audit.Success,
			TargetType: "setting", TargetID: SettingPortal, Details: map[string]any{
				"enabled":      map[string]bool{"old": old.Enabled, "new": next.Enabled},
				"organization": next.OrganizationID,
			}})
	})
	return out, err
}

// PublicPortal is what the unauthenticated landing page needs: whether it is on,
// the organization to file sessions under and its name, the page's own text, and
// the shared Quick Assist brand it shows at the top.
type PublicPortal struct {
	Enabled          bool
	OrganizationID   uuid.UUID
	OrganizationName string
	Headline         string
	Message          string
	BrandTitle       string
	HasLogo          bool
}

// PublicPortal reads the portal for the public page. It checks no permission; it
// reports the portal off unless it is enabled, its organization still exists,
// and the dev scope lets automatic work reach that organization.
func (s *Service) PublicPortal(ctx context.Context) (PublicPortal, error) {
	var out PublicPortal
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadPortal(ctx, tx)
		if err != nil {
			return err
		}
		if !r.Enabled || r.OrganizationID == nil || !devscope.Allowed(*r.OrganizationID) {
			return nil
		}
		var name string
		if err := tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, *r.OrganizationID).Scan(&name); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			return err
		}
		b, err := loadBrand(ctx, tx)
		if err != nil {
			return err
		}
		out = PublicPortal{Enabled: true, OrganizationID: *r.OrganizationID, OrganizationName: name, Headline: r.Headline, Message: r.Message,
			BrandTitle: b.Title, HasLogo: len(b.Logo) > 0}
		return nil
	})
	return out, err
}

// PortalLogo is the shared Quick Assist branding logo (a PNG), which the public
// landing page shows. It checks no permission: it is the same logo the runner is
// handed. It reports not-found when there is no logo.
func (s *Service) PortalLogo(ctx context.Context) ([]byte, error) {
	var logo []byte
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadBrand(ctx, tx)
		logo = r.Logo
		return err
	})
	if err == nil && len(logo) == 0 {
		return nil, apperr.NotFound()
	}
	return logo, err
}

// PortalIntake is the caller's self-reported identity from the portal form.
type PortalIntake struct {
	Name, Company, Phone, Issue string
}

// StartPortalSession mints a one-time link for the portal's organization that
// carries the caller's identity, and returns the ticket trailer to append to the
// runner the page hands out. The link is created already 'used', so the only
// thing that can follow it is the single enrollment the runner makes after the
// user consents, exactly as a downloaded one-time link behaves. The portal must
// be on. These links are never test links: the portal being on is the
// administrator's acknowledgment that the same unsigned runner goes out.
func (s *Service) StartPortalSession(ctx context.Context, ip netip.Addr, in PortalIntake) ([]byte, error) {
	if !s.downloads.Allow(auth.LimitKey(ip)) {
		return nil, ErrRateLimited
	}
	pp, err := s.PublicPortal(ctx)
	if err != nil {
		return nil, err
	}
	if !pp.Enabled {
		return nil, ErrLinkUnavailable
	}
	name := clean(in.Name, maxIntakeName)
	company := clean(in.Company, maxIntakeCompany)
	phone := clean(in.Phone, maxIntakePhone)
	issue := clean(in.Issue, maxIntakeIssue)
	if name == "" && company == "" {
		return nil, apperr.Invalid("name", "Enter your name or your company.")
	}
	tok, err := newToken(PrefixOneTime)
	if err != nil {
		return nil, err
	}
	linkName := firstNonEmpty(company, name, "Instant Support request")
	var trailer []byte
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		now := s.now()
		var id uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO quick_assist_links
			(organization_id, site_id, kind, name, note, token_hash, state, test, portal,
			 intake_name, intake_company, intake_phone, intake_issue,
			 expires_at, created_by, created_at, used_at, last_used_at, download_count, bucket_at, code_hash)
			VALUES ($1, NULL, 'one_time', $2, '', $3, 'used', false, true,
			 $4, $5, $6, $7,
			 $8, NULL, $9, $9, $9, 1, $9, $10)
			RETURNING id`,
			pp.OrganizationID, linkName, hashToken(tok),
			name, company, phone, issue,
			now.Add(portalLinkLife), now, hashToken(LinkCode(tok))).Scan(&id); err != nil {
			return err
		}
		priv, _, _ := s.signing()
		t, err := qaticketSign(priv, id, s.publicURL, now.Add(ticketLife))
		if err != nil {
			return err
		}
		trailer = t
		return s.audit.Write(ctx, tx, audit.Event{
			Actor:          audit.Actor{Type: audit.ActorSystem, Label: "instant support", SourceIP: ip},
			Action:         ActionLinkDownload,
			OrganizationID: pp.OrganizationID,
			TargetType:     "quick_assist_link", TargetID: id.String(), Outcome: audit.Success,
			Details: map[string]any{"portal": true, "company": company},
		})
	})
	if err != nil {
		return nil, err
	}
	return trailer, nil
}

func firstNonEmpty(ss ...string) string {
	for _, s := range ss {
		if s != "" {
			return s
		}
	}
	return ""
}

// portalNoticeDetail is the body of a break-fix request's notice: the caller's
// company, phone and issue, in their own words, ending with where to answer.
func portalNoticeDetail(company, phone, issue string) string {
	var parts []string
	if company != "" {
		parts = append(parts, company)
	}
	if phone != "" {
		parts = append(parts, "phone "+phone)
	}
	d := strings.Join(parts, ", ")
	if issue != "" {
		if d != "" {
			d += ". "
		}
		d += "Issue: " + issue
	}
	if d != "" {
		d += ". "
	}
	return d + "Open Quick Assist in the console to accept."
}
