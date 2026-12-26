package wallpaper

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// What an agent may read: the design its own organization uses, while the
// organization shows the wallpaper, and that design's pictures. Nothing else
// exists for it.

// effective is the SQL of a device's design id.
const effective = `SELECT CASE WHEN a.organization_id IS NULL THEN st.default_design_id ELSE a.design_id END
	FROM devices dv JOIN organizations o ON o.id = dv.organization_id AND o.session_wallpaper
	LEFT JOIN wallpaper_assignments a ON a.organization_id = o.id
	LEFT JOIN wallpaper_settings st ON true
	WHERE dv.id = $1`

// DeviceDesign is the document of the device's design.
func (s *Service) DeviceDesign(ctx context.Context, device, design uuid.UUID) ([]byte, error) {
	var doc string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT document FROM wallpaper_designs WHERE id = $2 AND id = (`+effective+`)`, device, design).Scan(&doc)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return []byte(doc), err
}

// DevicePicture is one picture of the device's design.
func (s *Service) DevicePicture(ctx context.Context, device uuid.UUID, sha string) ([]byte, error) {
	var b []byte
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT data FROM wallpaper_assets WHERE sha256 = $2 AND design_id = (`+effective+`)`, device, sha).Scan(&b)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return b, err
}
