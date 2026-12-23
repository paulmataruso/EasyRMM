package monitoring

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/devscope"
)

// Warranty and operating system support alerts (ADR-0118). Both read the
// effective dates of the device's asset record. The threshold is how many days
// before the date the alert opens; it stays open once the date has passed, and
// resolves when the date moves further off than the threshold (a renewal, an
// upgrade), is removed, or the asset is retired. A device without a date opens
// nothing: unknown is not ended.
const (
	KindWarranty  = "warranty"
	KindOSSupport = "os_support"
)

// lifecycleDue is each device's days left, per kind: negative once past.
const lifecycleDue = `SELECT d.id AS device_id, d.organization_id, d.site_id, k.kind, k.until - $1::date AS days, k.until
	FROM assets a JOIN devices d ON d.id = a.device_id AND NOT d.quick_assist
	CROSS JOIN LATERAL (VALUES ('warranty', a.warranty_expiry), ('os_support', a.os_eol_date)) AS k (kind, until)
	WHERE k.until IS NOT NULL AND a.status NOT IN ('retired', 'disposed')`

func lifecycleDetail(kind string, until time.Time, days int) string {
	what := "Warranty"
	if kind == KindOSSupport {
		what = "Operating system support"
	}
	date := until.Format(time.DateOnly)
	switch {
	case days < 0:
		return fmt.Sprintf("%s ended on %s.", what, date)
	case days == 0:
		return fmt.Sprintf("%s ends today, %s.", what, date)
	case days == 1:
		return fmt.Sprintf("%s ends tomorrow, %s.", what, date)
	}
	return fmt.Sprintf("%s ends on %s, in %d days.", what, date, days)
}

// evaluateLifecycle opens, updates and resolves the two kinds' alerts.
func evaluateLifecycle(ctx context.Context, tx pgx.Tx, now time.Time) (opened []OpenedAlert, resolved int, err error) {
	rows, err := tx.Query(ctx, `WITH due AS (`+lifecycleDue+`)
		SELECT p.id, v.device_id, v.organization_id, v.kind, v.days, v.until, a.id, a.last_value, a.detail
		FROM alert_policies p
		JOIN due v ON v.kind = p.kind AND (p.organization_id IS NULL
			OR (p.organization_id = v.organization_id AND (p.site_id IS NULL OR p.site_id = v.site_id)))
		LEFT JOIN alerts a ON a.policy_id = p.id AND a.device_id = v.device_id AND a.status <> 'resolved'
		LEFT JOIN alert_suppressions sup ON sup.device_id = v.device_id AND sup.kind = p.kind
		WHERE p.enabled AND p.threshold IS NOT NULL AND sup.id IS NULL AND v.days <= p.threshold`, now)
	if err != nil {
		return nil, 0, err
	}
	var ids, devices []uuid.UUID
	var details []string
	var values []float64
	var upIDs []uuid.UUID
	var upDetails []string
	var upValues []float64
	for rows.Next() {
		var policy, device, org uuid.UUID
		var kind string
		var days int
		var until time.Time
		var alert *uuid.UUID
		var last *float64
		var detail *string
		if err := rows.Scan(&policy, &device, &org, &kind, &days, &until, &alert, &last, &detail); err != nil {
			rows.Close()
			return nil, 0, err
		}
		text := lifecycleDetail(kind, until, days)
		switch {
		case alert != nil:
			if *last != float64(days) || *detail != text {
				upIDs, upDetails, upValues = append(upIDs, *alert), append(upDetails, text), append(upValues, float64(days))
			}
		case devscope.Allowed(org):
			ids, devices = append(ids, policy), append(devices, device)
			details, values = append(details, text), append(values, float64(days))
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, 0, err
	}
	if len(ids) > 0 {
		opened, err = insertOpened(ctx, tx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, detail, value, last_value, opened_at)
			SELECT p.id, x.device_id, p.name, p.kind, p.threshold, p.minutes, p.severity, x.detail, x.value, x.value, $5
			FROM unnest($1::uuid[], $2::uuid[], $3::text[], $4::float8[]) AS x(policy_id, device_id, detail, value)
			JOIN alert_policies p ON p.id = x.policy_id
			ON CONFLICT (policy_id, device_id, subject) WHERE status <> 'resolved' DO NOTHING
			RETURNING id, device_id, (SELECT organization_id FROM devices WHERE id = device_id), kind, severity, name`,
			ids, devices, details, values, now)
		if err != nil {
			return nil, 0, err
		}
	}
	if len(upIDs) > 0 {
		if _, err := tx.Exec(ctx, `UPDATE alerts a SET last_value = x.value, detail = x.detail
			FROM unnest($1::uuid[], $2::float8[], $3::text[]) AS x(id, value, detail)
			WHERE a.id = x.id AND a.status <> 'resolved'`, upIDs, upValues, upDetails); err != nil {
			return nil, 0, err
		}
	}
	tag, err := tx.Exec(ctx, `WITH due AS (`+lifecycleDue+`)
		UPDATE alerts a SET status = 'resolved', resolved_at = $2, resolution = 'cleared'
		WHERE a.kind IN ('warranty', 'os_support') AND a.status <> 'resolved'
		  AND NOT EXISTS (SELECT 1 FROM due v WHERE v.device_id = a.device_id AND v.kind = a.kind AND v.days <= a.threshold)`,
		now, now)
	if err != nil {
		return nil, 0, err
	}
	return opened, int(tag.RowsAffected()), nil
}
