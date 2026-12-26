package wallpaper

import (
	"bytes"
	"context"
	"errors"
	"image"
	"image/jpeg"
	"image/png"
	"net/http"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/image/draw"

	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Limits of an upload.
const (
	// MaxUpload is the largest file taken.
	MaxUpload = 8 << 20
	// maxSide bounds a picture's width and height before it is decoded, so
	// that a small file cannot make the server allocate gigabytes.
	maxSide = 8000
)

// Asset is an uploaded picture.
type Asset struct {
	SHA256      string `json:"sha256"`
	ContentType string `json:"contentType"`
	Width       int    `json:"width"`
	Height      int    `json:"height"`
	Data        []byte `json:"-"`
}

// prepare checks an upload and encodes it again: only its pixels are kept, at
// most wallpaperdesign.MaxAssetPixels on the longer side.
func prepare(body []byte) (*Asset, error) {
	refuse := func(msg string) (*Asset, error) { return nil, apperr.Invalid("file", msg) }
	if len(body) > MaxUpload {
		return refuse("The picture must be 8 MB or smaller.")
	}
	cfg, format, err := image.DecodeConfig(bytes.NewReader(body))
	if err != nil || (format != "png" && format != "jpeg") {
		return refuse("Upload a PNG or JPEG picture.")
	}
	if cfg.Width < 1 || cfg.Height < 1 || cfg.Width > maxSide || cfg.Height > maxSide {
		return refuse("The picture must be at most 8000 by 8000 pixels.")
	}
	img, _, err := image.Decode(bytes.NewReader(body))
	if err != nil {
		return refuse("The picture cannot be read: it may be damaged.")
	}
	w, h := img.Bounds().Dx(), img.Bounds().Dy()
	if long := max(w, h); long > wallpaperdesign.MaxAssetPixels {
		w, h = max(1, w*wallpaperdesign.MaxAssetPixels/long), max(1, h*wallpaperdesign.MaxAssetPixels/long)
		small := image.NewNRGBA(image.Rect(0, 0, w, h))
		draw.ApproxBiLinear.Scale(small, small.Bounds(), img, img.Bounds(), draw.Src, nil)
		img = small
	}
	var out bytes.Buffer
	if format == "jpeg" {
		err = jpeg.Encode(&out, img, &jpeg.Options{Quality: 92})
	} else {
		err = png.Encode(&out, img)
	}
	if err != nil {
		return nil, err
	}
	if out.Len() > wallpaperdesign.MaxAssetBytes {
		return refuse("The picture is too large to keep. Use a smaller one.")
	}
	return &Asset{SHA256: wallpaperdesign.Hash(out.Bytes()), ContentType: http.DetectContentType(out.Bytes()), Width: w, Height: h, Data: out.Bytes()}, nil
}

// Upload stores a picture for a design.
func (s *Service) Upload(ctx context.Context, c access.Caller, design uuid.UUID, body []byte) (*Asset, error) {
	if err := mayEdit(c); err != nil {
		return nil, err
	}
	a, err := prepare(body)
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		d, err := read(ctx, tx, design, " FOR UPDATE")
		if err != nil {
			return err
		}
		// Room is made from pictures the saved design does not use.
		used := d.Document.Assets()
		if used == nil {
			used = []string{}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM wallpaper_assets WHERE design_id = $1 AND sha256 IN (
				SELECT sha256 FROM wallpaper_assets WHERE design_id = $1 AND NOT sha256 = ANY ($2)
				ORDER BY created_at DESC OFFSET $3)`, design, used, max(0, maxAssets-len(used)-1)); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO wallpaper_assets (design_id, sha256, content_type, width, height, data)
			VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT (design_id, sha256) DO UPDATE SET created_at = now()`,
			design, a.SHA256, a.ContentType, a.Width, a.Height, a.Data); err != nil {
			return err
		}
		return s.record(ctx, tx, c, "wallpaper.asset_upload", design.String(), d.Name,
			map[string]any{"sha256": a.SHA256, "width": a.Width, "height": a.Height, "bytes": len(a.Data)})
	})
	if err != nil {
		return nil, err
	}
	return a, nil
}

func asset(ctx context.Context, tx pgx.Tx, design uuid.UUID, sha string) (*Asset, error) {
	a := &Asset{SHA256: sha}
	err := tx.QueryRow(ctx, `SELECT content_type, width, height, data FROM wallpaper_assets WHERE design_id = $1 AND sha256 = $2`, design, sha).
		Scan(&a.ContentType, &a.Width, &a.Height, &a.Data)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return a, err
}

// Picture reads one of a design's pictures for the editor.
func (s *Service) Picture(ctx context.Context, c access.Caller, design uuid.UUID, sha string) (a *Asset, err error) {
	if err := mayEdit(c); err != nil {
		return nil, err
	}
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		a, err = asset(ctx, tx, design, sha)
		return err
	})
	return a, err
}
