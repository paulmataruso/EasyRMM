package agents

import (
	"context"
	"crypto/ed25519"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// SkewQuiet is how long without a refusal ends a run of them: the next refusal then starts the count again.
const SkewQuiet = time.Hour

// RecordClockSkew notes that a signed request was refused for its clock (ErrClockSkew). It is called with the whole
// request, after the refusal was decided, and keeps a count only for a request whose signature verifies with the
// device's own key: the header alone proves nothing, and a device's ID is no secret. The skew is the device's clock
// minus the server's, in seconds (positive: the device is ahead). A request that does not verify, or names no enrolled
// device, changes nothing. The error is for the caller's log; the refusal itself does not depend on it.
func (s *Service) RecordClockSkew(ctx context.Context, header, method, target string, body []byte) error {
	a, err := agentproto.Parse(header)
	if err != nil {
		return nil //nolint:nilerr // an unparsable header changes nothing, as documented above
	}
	id, err := uuid.Parse(a.Device)
	if err != nil {
		return nil //nolint:nilerr // a header naming no device changes nothing, as documented above
	}
	now := s.now()
	skew := clampSeconds(time.Unix(a.Timestamp, 0).Sub(now))
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var key []byte
		err := tx.QueryRow(ctx, `SELECT agent_public_key FROM devices WHERE id = $1 AND agent_public_key IS NOT NULL`, id).Scan(&key)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if !a.Verify(ed25519.PublicKey(key), method, target, body) {
			return nil
		}
		_, err = tx.Exec(ctx, `INSERT INTO device_clock_skew (device_id, refusals, first_at, last_at, last_skew_seconds)
			VALUES ($1, 1, $2, $2, $3)
			ON CONFLICT (device_id) DO UPDATE SET
				refusals = CASE WHEN device_clock_skew.last_at < $2::timestamptz - make_interval(secs => $4) THEN 1 ELSE device_clock_skew.refusals + 1 END,
				first_at = CASE WHEN device_clock_skew.last_at < $2::timestamptz - make_interval(secs => $4) THEN $2 ELSE device_clock_skew.first_at END,
				last_at = $2, last_skew_seconds = $3`,
			id, now, skew, SkewQuiet.Seconds())
		return err
	})
}

// clampSeconds is d in whole seconds, held within what the column keeps.
func clampSeconds(d time.Duration) int32 {
	const limit = 1 << 30
	return int32(max(-limit, min(limit, int64(d/time.Second))))
}
