package monitoring

import (
	"context"
	"errors"
	"fmt"
	"math"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/devscope"
)

// KindClockSkew is the alert of a device whose requests the server refuses because its clock is more than five
// minutes from the server's (ADR-0086, amendment 1). It belongs to no policy; the evaluation opens and resolves it
// from device_clock_skew, which the agent API fills when it refuses such a request. While it is open, agent_silent
// does not open for the same device: the device is not silent, it is wrong, and this alert says how to fix it.
const KindClockSkew = "clock_skew"

// SkewWindow is how recent the last refusal must be for the alert to stand. A device that checks in again stops
// being refused, and the alert resolves this long after its last refusal.
const SkewWindow = 10 * time.Minute

// skewSubject keeps one open alert per device.
const skewSubject = "clock"

// SkewDetail is the alert's text: how far the clock is, which way, and what to do.
func SkewDetail(skewSeconds int32, refusals int64, since time.Time) string {
	s := math.Abs(float64(skewSeconds))
	dir := "ahead of"
	if skewSeconds < 0 {
		dir = "behind"
	}
	return fmt.Sprintf("This computer's clock is %s %s the server's, and the server has refused its agent %d times since %s UTC "+
		"because requests must be within five minutes. Check the time zone and the time source on its Time tab; the agent connects again by itself once the clock is right.",
		humanDuration(s), dir, refusals, since.UTC().Format("15:04"))
}

func humanDuration(s float64) string {
	switch {
	case s >= 2*86400:
		return fmt.Sprintf("%.1f days", s/86400)
	case s >= 2*3600:
		return fmt.Sprintf("%.1f hours", s/3600)
	case s >= 120:
		return fmt.Sprintf("%.0f minutes", s/60)
	}
	return fmt.Sprintf("%.0f seconds", s)
}

// evaluateClockSkew opens the alert for each device refused within SkewWindow, keeps open ones up to date, and
// resolves those whose device has not been refused since.
func evaluateClockSkew(ctx context.Context, tx pgx.Tx, now time.Time) (opened []OpenedAlert, resolved int, err error) {
	tag, err := tx.Exec(ctx, `UPDATE alerts a SET status = 'resolved', resolved_at = $1, resolution = 'cleared'
		WHERE a.kind = $2 AND a.status <> 'resolved'
		  AND NOT EXISTS (SELECT 1 FROM device_clock_skew k WHERE k.device_id = a.device_id AND k.last_at >= $1::timestamptz - make_interval(secs => $3))`,
		now, KindClockSkew, SkewWindow.Seconds())
	if err != nil {
		return nil, 0, err
	}
	resolved = int(tag.RowsAffected())
	rows, err := tx.Query(ctx, `SELECT k.device_id, d.organization_id, k.last_skew_seconds, k.refusals, k.first_at,
			EXISTS (SELECT 1 FROM alerts a WHERE a.device_id = k.device_id AND a.kind = $2 AND a.status <> 'resolved')
		FROM device_clock_skew k JOIN devices d ON d.id = k.device_id
		WHERE k.last_at >= $1::timestamptz - make_interval(secs => $3)`, now, KindClockSkew, SkewWindow.Seconds())
	if err != nil {
		return nil, resolved, err
	}
	type skewed struct {
		device, org uuid.UUID
		skew        int32
		refusals    int64
		first       time.Time
		open        bool
	}
	var list []skewed
	for rows.Next() {
		var k skewed
		if err := rows.Scan(&k.device, &k.org, &k.skew, &k.refusals, &k.first, &k.open); err != nil {
			rows.Close()
			return nil, resolved, err
		}
		list = append(list, k)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, resolved, err
	}
	for _, k := range list {
		detail := SkewDetail(k.skew, k.refusals, k.first)
		value := math.Abs(float64(k.skew))
		if k.open {
			if _, err := tx.Exec(ctx, `UPDATE alerts SET last_value = $3, detail = left($4, 500)
				WHERE device_id = $1 AND kind = $2 AND status <> 'resolved' AND (last_value <> $3 OR detail <> left($4, 500))`,
				k.device, KindClockSkew, value, detail); err != nil {
				return nil, resolved, err
			}
			continue
		}
		if !devscope.Allowed(k.org) {
			continue
		}
		var o OpenedAlert
		err := tx.QueryRow(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
			VALUES (NULL, $1, 'Clock is wrong', $2, NULL, 0, 'critical', $3, 'Clock', left($4, 500), $5, $5, $6)
			ON CONFLICT (device_id, subject) WHERE kind = 'clock_skew' AND status <> 'resolved' DO NOTHING
			RETURNING id, device_id, $7::uuid, kind, severity, name`,
			k.device, KindClockSkew, skewSubject, detail, value, now, k.org).Scan(&o.ID, &o.DeviceID, &o.OrganizationID, &o.Kind, &o.Severity, &o.Name)
		switch {
		case errors.Is(err, pgx.ErrNoRows):
			continue
		case err != nil:
			return nil, resolved, err
		}
		opened = append(opened, o)
	}
	return opened, resolved, nil
}
