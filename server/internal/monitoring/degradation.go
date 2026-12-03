package monitoring

import (
	"context"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
)

// Degradation alerts (ADR-0065, slice 6): the hardware history says a thing is
// getting worse, whatever its level is today. Three kinds, each one alert per
// thing:
//
//   - battery_falling: a battery's wear rose by at least the policy's points
//     over the last DegradationDays (its capacity fell).
//   - disk_wear_rising: a disk's rated endurance used rose by at least the
//     policy's points over the last DegradationDays.
//   - disk_errors_rising: a disk's reallocated sectors plus NVMe media errors
//     rose by at least the policy's count over the last ErrorsDays.
//
// The rise is the latest sample less the lowest in the window, so a number that
// only goes up is its growth, and one that dips (a battery's full-charge
// capacity wobbles) is not counted twice. Two samples are needed. Wear and
// counts do not fall by themselves, so the alert resolves when the rise has
// left the window: the history still shows it on the Hardware tab. A reading
// that is more than a day old, or a disk or battery that is gone, changes
// nothing here (the existing rules resolve a battery taken out).
const (
	KindBatteryFalling   = "battery_falling"
	KindDiskWearRising   = "disk_wear_rising"
	KindDiskErrorsRising = "disk_errors_rising"
)

// Windows of the three kinds.
const (
	DegradationDays = 30
	ErrorsDays      = 7
)

func isDegradationKind(k string) bool {
	return k == KindBatteryFalling || k == KindDiskWearRising || k == KindDiskErrorsRising
}

const degradationFactsSQL = `WITH vals AS (
		SELECT i.device_id, 'battery_falling' AS kind, left(i.item_key, 64) AS subject, i.label, (x.latest - x.lo)::float8 AS value
		FROM device_hardware_items i
		JOIN LATERAL (
			SELECT (array_agg(s.metric ORDER BY s.at DESC))[1] AS latest, min(s.metric) AS lo, count(*) AS n
			FROM device_hardware_item_samples s
			WHERE s.device_id = i.device_id AND s.kind = 'battery' AND s.item_key = i.item_key
			  AND s.at > $1::timestamptz - make_interval(secs => $3) AND s.at <= $1
		) x ON true
		WHERE i.kind = 'battery' AND i.item_key <> '' AND x.n >= 2 AND i.received_at > $1::timestamptz - make_interval(secs => $2)
		UNION ALL
		SELECT h.device_id, 'disk_wear_rising', h.disk_key, h.name || CASE WHEN h.model = '' THEN '' ELSE ' · ' || h.model END, (x.latest - x.lo)::float8
		FROM device_disk_health h
		JOIN LATERAL (
			SELECT (array_agg(s.wear ORDER BY s.at DESC))[1] AS latest, min(s.wear) AS lo, count(*) AS n
			FROM device_disk_health_samples s
			WHERE s.device_id = h.device_id AND s.disk_key = h.disk_key AND s.wear IS NOT NULL
			  AND s.at > $1::timestamptz - make_interval(secs => $3) AND s.at <= $1
		) x ON true
		WHERE h.missing_since IS NULL AND x.n >= 2 AND h.received_at > $1::timestamptz - make_interval(secs => $2)
		UNION ALL
		SELECT h.device_id, 'disk_errors_rising', h.disk_key, h.name || CASE WHEN h.model = '' THEN '' ELSE ' · ' || h.model END, (x.latest - x.lo)::float8
		FROM device_disk_health h
		JOIN LATERAL (
			SELECT (array_agg(s.errs ORDER BY s.at DESC))[1] AS latest, min(s.errs) AS lo, count(*) AS n
			FROM (SELECT at, coalesce(reallocated, 0) + coalesce(media_errors, 0) AS errs
				FROM device_disk_health_samples
				WHERE device_id = h.device_id AND disk_key = h.disk_key AND (reallocated IS NOT NULL OR media_errors IS NOT NULL)
				  AND at > $1::timestamptz - make_interval(secs => $4) AND at <= $1) s
		) x ON true
		WHERE h.missing_since IS NULL AND x.n >= 2 AND h.received_at > $1::timestamptz - make_interval(secs => $2)
	)
	SELECT p.id, d.id, p.kind, p.threshold, v.subject, v.label, v.value, a.id
	FROM alert_policies p
	JOIN devices d ON p.organization_id IS NULL
		OR (p.organization_id = d.organization_id AND (p.site_id IS NULL OR p.site_id = d.site_id))
	JOIN vals v ON v.device_id = d.id AND v.kind = p.kind
	LEFT JOIN alerts a ON a.policy_id = p.id AND a.device_id = d.id AND a.subject = v.subject AND a.status <> 'resolved'
	LEFT JOIN alert_suppressions sup ON sup.device_id = d.id AND sup.kind = p.kind AND (sup.subject = '' OR sup.subject = v.subject)
	WHERE p.enabled AND p.kind IN ('battery_falling', 'disk_wear_rising', 'disk_errors_rising') AND p.threshold IS NOT NULL AND sup.id IS NULL
	  AND (a.id IS NOT NULL OR v.value >= p.threshold)`

func loadDegradationFacts(ctx context.Context, tx pgx.Tx, now time.Time) ([]hardwareFact, error) {
	rows, err := tx.Query(ctx, degradationFactsSQL, now, hardwareFreshness.Seconds(),
		(DegradationDays * 24 * time.Hour).Seconds(), (ErrorsDays * 24 * time.Hour).Seconds())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []hardwareFact
	for rows.Next() {
		var f hardwareFact
		if err := rows.Scan(&f.policyID, &f.deviceID, &f.kind, &f.threshold, &f.subject, &f.label, &f.value, &f.alertID); err != nil {
			return nil, err
		}
		out = append(out, f)
	}
	return out, rows.Err()
}

// degradationDetail says in words how much a thing got worse, for the three
// kinds; false for any other.
func degradationDetail(f *hardwareFact) (string, bool) {
	switch f.kind {
	case KindBatteryFalling:
		return fmt.Sprintf("Capacity fell: wear rose %.0f points in %d days", f.value, DegradationDays), true
	case KindDiskWearRising:
		return fmt.Sprintf("Endurance used rose %.0f points in %d days", f.value, DegradationDays), true
	case KindDiskErrorsRising:
		return fmt.Sprintf("%.0f more reallocated sectors and media errors in %d days", f.value, ErrorsDays), true
	}
	return "", false
}
