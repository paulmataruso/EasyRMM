package hardware

import (
	"context"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// History and "read now" of the hardware beyond disks (ADR-0065, slices 6
// and 7). The numbers worth a chart are a battery's wear, a memory
// controller's uncorrected errors, the Windows hardware error events and
// temperatures; each reading adds at most one sample an hour per thing.

const (
	// SampleEvery is the least time between two samples of one thing.
	SampleEvery = 55 * time.Minute
	// MaxSampledTemperatures is how many temperature sensors of one device
	// are kept in the history: a server may report fifty, a chart of the
	// first sixteen is what anyone reads.
	MaxSampledTemperatures = 16
	// ReadNowEvery is the least time between two readings asked for by
	// people.
	ReadNowEvery = 5 * time.Minute
	// HistoryDaysMax is the longest history asked for.
	HistoryDaysMax = 730
	// maxPoints bounds an answer.
	maxPoints = 2000
)

// sampled reports whether an item's number goes in the history: a battery's
// wear, a controller's or the events' error counts, a temperature.
func sampled(it Item) bool {
	if it.Metric == nil || it.Key == "" {
		return false
	}
	switch it.Kind {
	case KindBattery, KindMemoryErrors, KindWHEA:
		return true
	case KindSensor:
		return strings.HasPrefix(it.Key, "temperature:")
	}
	return false
}

// queueSamples adds one sample of each thing that has a number, unless it
// was sampled less than SampleEvery ago.
func queueSamples(b *pgx.Batch, deviceID uuid.UUID, items []Item, now time.Time) {
	var kinds, keys, states []string
	var metrics []float64
	temps := 0
	for _, it := range items {
		if !sampled(it) {
			continue
		}
		if it.Kind == KindSensor {
			if temps == MaxSampledTemperatures {
				continue
			}
			temps++
		}
		kinds, keys, states, metrics = append(kinds, it.Kind), append(keys, it.Key), append(states, it.State), append(metrics, *it.Metric)
	}
	if len(kinds) == 0 {
		return
	}
	b.Queue(`INSERT INTO device_hardware_item_samples (device_id, kind, item_key, at, state, metric)
		SELECT $1, x.kind, x.key, $5, x.state, x.metric
		FROM unnest($2::text[], $3::text[], $4::text[], $6::float8[]) AS x(kind, key, state, metric)
		WHERE NOT EXISTS (SELECT 1 FROM device_hardware_item_samples s
			WHERE s.device_id = $1 AND s.kind = x.kind AND s.item_key = x.key AND NOT s.daily AND s.at > $5::timestamptz - make_interval(secs => $7))
		ON CONFLICT DO NOTHING`, deviceID, kinds, keys, states, now, metrics, SampleEvery.Seconds())
}

// thinItemDay makes one day's samples one row per thing: the day's worst
// state and its highest number (a temperature's peak; a wear or an error
// count only rises, so it is also the day's last).
func (s *Service) thinItemDay(ctx context.Context, tx pgx.Tx, from, to time.Time) (int64, error) {
	tag, err := tx.Exec(ctx, `WITH gone AS (
			DELETE FROM device_hardware_item_samples
			WHERE NOT daily AND at >= $1 AND at < $2
			RETURNING *
		)
		INSERT INTO device_hardware_item_samples (device_id, kind, item_key, at, daily, state, metric)
		SELECT device_id, kind, item_key, date_trunc('day', at, 'UTC'), true,
			(array_agg(state ORDER BY array_position($3::text[], state)))[1], max(metric)
		FROM gone
		GROUP BY device_id, kind, item_key, date_trunc('day', at, 'UTC')
		ON CONFLICT DO NOTHING`, from, to, worstFirst)
	return tag.RowsAffected(), err
}

// Point is one sample of a thing's history.
type Point struct {
	At     time.Time `json:"at"`
	State  string    `json:"state"`
	Metric float64   `json:"metric"`
}

// Trend is what a thing's history says: its first and latest numbers and
// the span between them, so that the console can say "wear rose 3 points in
// 30 days" without drawing the chart.
type Trend struct {
	Kind   string  `json:"kind"`
	Key    string  `json:"key"`
	Days   int     `json:"days"`
	Points []Point `json:"points"`
	// Change is the latest number minus the first, 0 with fewer than two
	// points.
	Change float64 `json:"change"`
}

// History returns a thing's samples of the last days days (1 to
// HistoryDaysMax), oldest first, for a caller who may view the device. A
// thing that has none gives no points.
func (s *Service) History(ctx context.Context, c access.Caller, deviceID uuid.UUID, kind, key string, days int) (*Trend, error) {
	if _, err := devices.Lookup(ctx, s.db, c, deviceID); err != nil {
		return nil, err
	}
	switch kind {
	case KindBattery, KindMemoryErrors, KindWHEA, KindSensor:
	default:
		return nil, apperr.Invalid("kind", "Use battery, memory_errors, whea or sensor.")
	}
	if days < 1 || days > HistoryDaysMax {
		return nil, apperr.Invalid("days", "Use a number of days from 1 to 730.")
	}
	out := &Trend{Kind: kind, Key: key, Days: days, Points: []Point{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT at, state, metric FROM (
				SELECT at, state, metric FROM device_hardware_item_samples
				WHERE device_id = $1 AND kind = $2 AND item_key = $3 AND at >= now() - make_interval(days => $4)
				ORDER BY at DESC LIMIT $5) x ORDER BY at`, deviceID, kind, key, days, maxPoints)
		if err != nil {
			return err
		}
		out.Points, err = pgx.CollectRows(rows, pgx.RowToStructByPos[Point])
		return err
	})
	if err != nil {
		return nil, err
	}
	if out.Points == nil {
		out.Points = []Point{}
	}
	if n := len(out.Points); n > 1 {
		out.Change = out.Points[n-1].Metric - out.Points[0].Metric
	}
	return out, nil
}

// SetAudit gives the service the audit log its requests are written to.
func (s *Service) SetAudit(a *audit.Logger) { s.audit = a }

// ReadNow asks the device's agent for a hardware reading at once: the next
// heartbeat answer carries the request once. A person with the right to edit
// the device may, at most once in ReadNowEvery; an earlier request that was
// not yet carried out counts. It is recorded in the audit log.
func (s *Service) ReadNow(ctx context.Context, c access.Caller, deviceID uuid.UUID) error {
	dev, err := devices.Lookup(ctx, s.db, c, deviceID)
	if err != nil {
		return err
	}
	if dev.Agent == nil {
		return apperr.Conflict("no_agent", "This computer has no EasyRMM agent to read its hardware.")
	}
	if !c.Can(rbac.PermDeviceEdit, rbac.Site(dev.OrganizationID, dev.SiteID)) {
		return apperr.Forbidden()
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `INSERT INTO device_hardware_read_requests AS r (device_id, requested_at) VALUES ($1, now())
			ON CONFLICT (device_id) DO UPDATE SET requested_at = now(), delivered_at = NULL
			WHERE r.requested_at < now() - make_interval(secs => $2)`, deviceID, ReadNowEvery.Seconds())
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return apperr.TooMany("read_now_too_soon", "A reading was asked for less than 5 minutes ago. Try again later.", ReadNowEvery)
		}
		if s.audit == nil {
			return nil
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: "device.hardware_read", Outcome: audit.Success,
			OrganizationID: dev.OrganizationID, SiteID: dev.SiteID, DeviceID: deviceID, TargetType: "device", TargetID: deviceID.String(),
		})
	})
}
