package auditfwd

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Recent deliveries of a destination (ADR-0060, Forwarding): each batch the
// forwarder sent or failed to send, and each test message, so that someone who
// set a destination can see what went to it.

// keptDeliveries is how many a destination keeps.
const keptDeliveries = 50

// Delivery is one attempt.
type Delivery struct {
	At      time.Time `json:"at"`
	Kind    string    `json:"kind"` // test, audit or logs
	OK      bool      `json:"ok"`
	Events  int       `json:"events"`
	Message string    `json:"message,omitempty"`
}

// recordDelivery notes an attempt, and keeps only the latest keptDeliveries. A
// failure that repeats the last one's message is not noted again, so that a
// collector that is down does not fill the list with one line a minute.
func recordDelivery(ctx context.Context, tx pgx.Tx, id uuid.UUID, kind string, ok bool, events int, msg string) error {
	msg = cutString(msg, 1000)
	if !ok {
		var same bool
		if err := tx.QueryRow(ctx, `SELECT coalesce((SELECT NOT ok AND message = $2 AND kind = $3 FROM syslog_deliveries
			WHERE destination_id = $1 ORDER BY id DESC LIMIT 1), false)`, id, msg, kind).Scan(&same); err != nil {
			return err
		}
		if same {
			return nil
		}
	}
	if _, err := tx.Exec(ctx, `INSERT INTO syslog_deliveries (destination_id, kind, ok, events, message) VALUES ($1, $2, $3, $4, $5)`, id, kind, ok, events, msg); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `DELETE FROM syslog_deliveries WHERE destination_id = $1 AND id NOT IN
		(SELECT id FROM syslog_deliveries WHERE destination_id = $1 ORDER BY id DESC LIMIT $2)`, id, keptDeliveries)
	return err
}

// Deliveries lists a destination's recent attempts, newest first, for the
// owner that holds it.
func (s *Service) Deliveries(ctx context.Context, o Owner, id uuid.UUID) ([]Delivery, error) {
	out := []Delivery{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := loadRow(ctx, tx, id, false)
		if err != nil {
			return err
		}
		if r == nil || !r.owned(o) {
			return apperr.NotFound()
		}
		rows, err := tx.Query(ctx, `SELECT at, kind, ok, events, message FROM syslog_deliveries WHERE destination_id = $1 ORDER BY id DESC`, id)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d Delivery
			if err := rows.Scan(&d.At, &d.Kind, &d.OK, &d.Events, &d.Message); err != nil {
				return err
			}
			out = append(out, d)
		}
		return rows.Err()
	})
	return out, err
}
