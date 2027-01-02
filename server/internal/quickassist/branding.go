package quickassist

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"image"
	"image/draw"
	"image/jpeg" // registers the decoder: a logo may be a JPEG
	"image/png"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	xdraw "golang.org/x/image/draw"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// SettingBranding holds the splash's branding (ADR-0080, amended 2026-12-12):
// one brand for the whole server, shown on every session's splash window.
const SettingBranding = "quickassist.branding"

// Limits of the branding.
const (
	MaxBrandTitle   = 60
	MaxBrandMessage = 300
	// MaxLogoUpload is the largest file accepted; MaxLogoSide and MaxLogoPixels
	// bound what it may decode to (a small file can hold a huge picture).
	MaxLogoUpload = 2 << 20
	MaxLogoSide   = 4096
	MaxLogoPixels = 16_000_000
	// LogoSide is the side of the square the stored logo fits in.
	LogoSide = 256
)

// Branding is what the console shows and the runner receives, apart from the
// logo's bytes. Theme, Accent and Banner are the v2 appearance (ADR-0145): the
// runner app's color scheme ("dark" default or "light"), its accent color (a
// hex color, or empty for the built-in EasyRMM accent), and the Direct engine
// overlay bar's text template.
type Branding struct {
	Title      string    `json:"title"`
	Message    string    `json:"message"`
	HasLogo    bool      `json:"hasLogo"`
	LogoSHA256 string    `json:"logoSha256,omitempty"`
	Theme      string    `json:"theme"`
	Accent     string    `json:"accent"`
	Banner     string    `json:"banner"`
	UpdatedAt  time.Time `json:"updatedAt,omitzero"`
}

// RunnerBranding is Branding with the logo as PNG bytes, for the runner.
type RunnerBranding struct {
	Branding
	Logo string `json:"logo,omitempty"` // base64 PNG
}

// BrandingPatch is a change to the text: only the fields that are set.
type BrandingPatch struct {
	Title   *string `json:"title"`
	Message *string `json:"message"`
	Theme   *string `json:"theme"`
	Accent  *string `json:"accent"`
	Banner  *string `json:"banner"`
}

type brandRecord struct {
	Title      string    `json:"title"`
	Message    string    `json:"message"`
	Logo       []byte    `json:"logo,omitempty"` // PNG
	LogoSHA256 string    `json:"logoSha256,omitempty"`
	Theme      string    `json:"theme,omitempty"`
	Accent     string    `json:"accent,omitempty"`
	Banner     string    `json:"banner,omitempty"`
	UpdatedAt  time.Time `json:"updatedAt"`
}

func (r brandRecord) public() Branding {
	return Branding{Title: r.Title, Message: r.Message, HasLogo: len(r.Logo) > 0, LogoSHA256: r.LogoSHA256,
		Theme: r.Theme, Accent: r.Accent, Banner: r.Banner, UpdatedAt: r.UpdatedAt}
}

// CleanBrandText trims s, allows letters, marks, numbers, punctuation, symbols
// and spaces (and line breaks when multiline), and refuses anything longer than
// limit characters or holding a control character.
func CleanBrandText(field, s string, limit int, multiline bool) (string, error) {
	s = strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n"))
	if !utf8.ValidString(s) {
		return "", apperr.Invalid(field, "That text is not valid.")
	}
	if utf8.RuneCountInString(s) > limit {
		return "", apperr.Invalid(field, "Use at most "+strconv.Itoa(limit)+" characters.")
	}
	for _, r := range s {
		if r == '\n' && multiline {
			continue
		}
		if unicode.IsControl(r) || r == ' ' || r == ' ' || unicode.Is(unicode.Cf, r) {
			return "", apperr.Invalid(field, "That text has a character that cannot be shown.")
		}
	}
	return s, nil
}

// ProcessLogo checks an uploaded picture and returns it as a PNG that fits in
// LogoSide pixels, with its SHA-256. Only pixels are kept: the file is decoded
// and drawn again, so no metadata or trailing data survives. A file that is not
// a PNG or JPEG, that is cut short, or whose size in pixels is beyond the
// limits (checked from its header, before anything is allocated) is refused.
func ProcessLogo(raw []byte) (pngBytes []byte, sum string, err error) {
	if len(raw) == 0 {
		return nil, "", apperr.Invalid("logo", "Choose a PNG or JPEG file.")
	}
	if len(raw) > MaxLogoUpload {
		return nil, "", apperr.Invalid("logo", "The file is larger than 2 MB.")
	}
	cfg, format, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil || (format != "png" && format != "jpeg") {
		return nil, "", apperr.Invalid("logo", "Use a PNG or JPEG picture.")
	}
	if cfg.Width < 16 || cfg.Height < 16 {
		return nil, "", apperr.Invalid("logo", "The picture is too small: use at least 16 by 16 pixels.")
	}
	if cfg.Width > MaxLogoSide || cfg.Height > MaxLogoSide || cfg.Width*cfg.Height > MaxLogoPixels {
		return nil, "", apperr.Invalid("logo", "The picture is too large: use at most 4096 by 4096 pixels.")
	}
	var src image.Image
	if format == "png" {
		src, err = png.Decode(bytes.NewReader(raw))
	} else {
		src, err = jpeg.Decode(bytes.NewReader(raw))
	}
	if err != nil {
		return nil, "", apperr.Invalid("logo", "The picture is damaged or incomplete.")
	}
	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	if w > LogoSide || h > LogoSide {
		if w >= h {
			h, w = max(1, h*LogoSide/w), LogoSide
		} else {
			w, h = max(1, w*LogoSide/h), LogoSide
		}
	}
	dst := image.NewNRGBA(image.Rect(0, 0, w, h))
	if w == b.Dx() && h == b.Dy() {
		draw.Draw(dst, dst.Bounds(), src, b.Min, draw.Src)
	} else {
		xdraw.CatmullRom.Scale(dst, dst.Bounds(), src, b, xdraw.Src, nil)
	}
	var out bytes.Buffer
	if err := (&png.Encoder{CompressionLevel: png.BestCompression}).Encode(&out, dst); err != nil {
		return nil, "", err
	}
	sha := sha256.Sum256(out.Bytes())
	return out.Bytes(), hex.EncodeToString(sha[:]), nil
}

func loadBrand(ctx context.Context, tx pgx.Tx) (brandRecord, error) {
	var raw []byte
	err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, SettingBranding).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return brandRecord{}, nil
	}
	if err != nil {
		return brandRecord{}, err
	}
	var r brandRecord
	if json.Unmarshal(raw, &r) != nil {
		return brandRecord{}, nil //nolint:nilerr // unreadable: the default
	}
	return r, nil
}

// GetBranding is the branding the console shows. It needs the platform-wide
// settings permission.
func (s *Service) GetBranding(ctx context.Context, c access.Caller) (Branding, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return Branding{}, err
	}
	var out Branding
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadBrand(ctx, tx)
		out = r.public()
		return err
	})
	return out, err
}

// BrandingLogo is the stored logo's PNG, for the console's preview.
func (s *Service) BrandingLogo(ctx context.Context, c access.Caller) ([]byte, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return nil, err
	}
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

// RunnerBranding is what the runner fetches after the user said yes: the
// server-wide brand. It holds nothing secret.
func (s *Service) RunnerBranding(ctx context.Context) (RunnerBranding, error) {
	var out RunnerBranding
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadBrand(ctx, tx)
		out.Branding = r.public()
		if len(r.Logo) > 0 {
			out.Logo = base64.StdEncoding.EncodeToString(r.Logo)
		}
		return err
	})
	return out, err
}

// SetBranding changes the text, and the logo when newLogo is not nil (an empty
// slice removes it), as one audited change that records the old and new text
// and the logo's hash. reset puts the default back.
func (s *Service) SetBranding(ctx context.Context, c access.Caller, p BrandingPatch, newLogo *[]byte, reset bool) (Branding, error) {
	if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
		return Branding{}, err
	}
	var logo []byte
	var logoSum string
	if newLogo != nil && len(*newLogo) > 0 {
		var err error
		if logo, logoSum, err = ProcessLogo(*newLogo); err != nil {
			return Branding{}, err
		}
	}
	var title, message string
	if p.Title != nil {
		var err error
		if title, err = CleanBrandText("title", *p.Title, MaxBrandTitle, false); err != nil {
			return Branding{}, err
		}
	}
	if p.Message != nil {
		var err error
		if message, err = CleanBrandText("message", *p.Message, MaxBrandMessage, true); err != nil {
			return Branding{}, err
		}
	}
	var theme, accent, banner string
	if p.Theme != nil {
		theme = strings.TrimSpace(*p.Theme)
		if theme != "" && theme != ThemeDark && theme != ThemeLight {
			return Branding{}, apperr.Invalid("theme", "The theme is dark or light.")
		}
	}
	if p.Accent != nil {
		accent = strings.TrimSpace(*p.Accent)
		if accent != "" && !accentPattern.MatchString(accent) {
			return Branding{}, apperr.Invalid("accent", "The accent is a hex color, like #2563eb.")
		}
	}
	if p.Banner != nil {
		var err error
		if banner, err = CleanBrandText("banner", *p.Banner, MaxBanner, false); err != nil {
			return Branding{}, err
		}
	}
	var by *uuid.UUID
	if c.Principal != nil {
		by = &c.Principal.UserID
	}
	var out Branding
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		old, err := loadBrand(ctx, tx)
		if err != nil {
			return err
		}
		next := old
		if reset {
			next = brandRecord{}
		} else {
			if p.Title != nil {
				next.Title = title
			}
			if p.Message != nil {
				next.Message = message
			}
			if p.Theme != nil {
				next.Theme = theme
			}
			if p.Accent != nil {
				next.Accent = accent
			}
			if p.Banner != nil {
				next.Banner = banner
			}
			if newLogo != nil {
				next.Logo, next.LogoSHA256 = logo, logoSum
			}
		}
		next.UpdatedAt = time.Now().UTC()
		raw, _ := json.Marshal(next)
		if _, err := tx.Exec(ctx, `INSERT INTO settings (key, value, updated_by) VALUES ($1, $2, $3)
			ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now(), updated_by = EXCLUDED.updated_by`,
			SettingBranding, raw, by); err != nil {
			return err
		}
		out = next.public()
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "quickassist.branding.update", Outcome: audit.Success,
			TargetType: "setting", TargetID: SettingBranding, Details: map[string]any{
				"reset":    reset,
				"title":    map[string]string{"old": old.Title, "new": next.Title},
				"message":  map[string]string{"old": old.Message, "new": next.Message},
				"logoHash": map[string]string{"old": old.LogoSHA256, "new": next.LogoSHA256},
			}})
	})
	return out, err
}
