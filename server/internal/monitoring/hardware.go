package monitoring

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

// Battery and hardware error alerts (ADR-0065, slices 3 and 4; the degradation
// kinds of slice 6 are in degradation.go and are applied by the same code). Both read the
// latest rows of device_hardware_items, which the server judged when the
// report arrived:
//
//   - battery: one alert per battery, opening when its wear (the share of the
//     design capacity it can no longer hold) reaches the policy's percentage.
//   - hardware_errors: one alert per device, opening when its uncorrected
//     hardware errors (memory errors the kernel counted since it started,
//     Windows hardware error events of the last 7 days) reach the policy's
//     count.
//
// A row that could not be read, or that is more than a day old, changes
// nothing: an open alert stays as it is. An alert resolves when its value falls
// below the threshold, a battery's with BatteryMargin points to spare so that
// a full-charge capacity that wobbles by a point does not flap it.

// Kinds of the two alerts.
const (
	KindBattery        = "battery"
	KindHardwareErrors = "hardware_errors"
	// KindRAIDDegraded is one alert a device: it opens when RAID arrays, virtual
	// drives or drives (Linux software RAID, StorCLI, PERCCLI) in a failing state
	// number at least the policy's count, and resolves when none is.
	KindRAIDDegraded = "raid_degraded"
	// KindServerHardware is one alert a device: it opens when power supplies,
	// fans, temperatures, memory modules, batteries or storage controllers that
	// the server's management controller reports over Redfish (ADR-0098) in a
	// failing state number at least the policy's count, and resolves when none
	// is. Its volumes and drives count in raid_degraded.
	KindServerHardware = "server_hardware"
)

// BatteryMargin is how far below its threshold, in points of wear, a battery
// must be for its alert to resolve.
const BatteryMargin = 2

// hardwareFreshness is how old a row may be and still be judged.
const hardwareFreshness = 24 * time.Hour

// hardwareFact is what one enabled battery or hardware error policy sees of
// one thing on a device it covers.
type hardwareFact struct {
	policyID, deviceID uuid.UUID
	kind               string
	threshold          int
	subject, label     string
	value              float64
	alertID            *uuid.UUID
}

const hardwareFactsSQL = `WITH vals AS (
		SELECT device_id, 'battery' AS kind, left(item_key, 64) AS subject, label, metric AS value
		FROM device_hardware_items
		WHERE kind = 'battery' AND item_key <> '' AND metric IS NOT NULL AND received_at > $1::timestamptz - make_interval(secs => $2)
		UNION ALL
		SELECT device_id, 'hardware_errors', '', '', sum(metric)
		FROM device_hardware_items
		WHERE (kind IN ('memory_errors', 'whea') OR (kind = 'diagnostic' AND item_key = 'memtest')) AND metric IS NOT NULL AND received_at > $1::timestamptz - make_interval(secs => $2)
		GROUP BY device_id
		UNION ALL
		SELECT device_id, 'raid_degraded', '', '', count(*) FILTER (WHERE state = 'failing')
		FROM device_hardware_items
		WHERE (kind IN ('raid', 'raid_volume', 'raid_drive') AND item_key <> '' OR kind IN ('bmc_volume', 'bmc_drive'))
		  AND received_at > $1::timestamptz - make_interval(secs => $2)
		GROUP BY device_id
		UNION ALL
		SELECT device_id, 'server_hardware', '', '', count(*) FILTER (WHERE state = 'failing')
		FROM device_hardware_items
		WHERE ((kind = 'sensor' AND item_key LIKE '%:redfish/%') OR (kind = 'psu' AND item_key LIKE 'redfish:%')
		       OR kind IN ('bmc_controller', 'bmc_memory', 'bmc_battery'))
		  AND received_at > $1::timestamptz - make_interval(secs => $2)
		GROUP BY device_id
	)
	SELECT p.id, d.id, p.kind, p.threshold, v.subject, v.label, v.value, a.id
	FROM alert_policies p
	JOIN devices d ON p.organization_id IS NULL
		OR (p.organization_id = d.organization_id AND (p.site_id IS NULL OR p.site_id = d.site_id))
	JOIN vals v ON v.device_id = d.id AND v.kind = p.kind
	LEFT JOIN alerts a ON a.policy_id = p.id AND a.device_id = d.id AND a.subject = v.subject AND a.status <> 'resolved'
	LEFT JOIN alert_suppressions sup ON sup.device_id = d.id AND sup.kind = p.kind AND (sup.subject = '' OR sup.subject = v.subject)
	WHERE p.enabled AND p.kind IN ('battery', 'hardware_errors', 'raid_degraded', 'server_hardware') AND p.threshold IS NOT NULL AND sup.id IS NULL
	  AND (a.id IS NOT NULL OR v.value >= p.threshold)`

func loadHardwareFacts(ctx context.Context, tx pgx.Tx, now time.Time) ([]hardwareFact, error) {
	rows, err := tx.Query(ctx, hardwareFactsSQL, now, hardwareFreshness.Seconds())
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

// decideHardware says what to do with a thing's alert.
func decideHardware(f *hardwareFact) action {
	margin := 0.0
	if f.kind == KindBattery {
		margin = BatteryMargin
	}
	switch {
	case f.alertID == nil && f.value >= float64(f.threshold):
		return actOpen
	case f.alertID == nil:
		return actNone
	case f.value < float64(f.threshold)-margin:
		return actResolve
	}
	return actUpdate
}

// hardwareDetail says in words what holds.
func hardwareDetail(f *hardwareFact) string {
	if d, ok := degradationDetail(f); ok {
		return d
	}
	if f.kind == KindBattery {
		return fmt.Sprintf("%.0f%% of its design capacity lost; holds %.0f%%", f.value, 100-f.value)
	}
	if f.kind == KindRAIDDegraded {
		return fmt.Sprintf("%.0f RAID arrays, virtual drives or drives are failing", f.value)
	}
	if f.kind == KindServerHardware {
		return fmt.Sprintf("%.0f power supplies, fans, temperatures, memory modules, batteries or storage controllers at the management controller are failing", f.value)
	}
	return fmt.Sprintf("%.0f uncorrected hardware errors", f.value)
}

// evaluateHardware opens, updates and resolves battery and hardware error
// alerts at now, returning the alerts it opened (for the automation engine)
// and how many it resolved.
func evaluateHardware(ctx context.Context, tx pgx.Tx, now time.Time) (opened []OpenedAlert, resolved int, err error) {
	list, err := loadHardwareFacts(ctx, tx, now)
	if err != nil {
		return nil, 0, err
	}
	rising, err := loadDegradationFacts(ctx, tx, now)
	if err != nil {
		return nil, 0, err
	}
	list = append(list, rising...)
	type row struct {
		ids, devices           []uuid.UUID
		subjects, labels, text []string
		values                 []float64
	}
	var opens, updates, resolves row
	for i := range list {
		f := &list[i]
		act := decideHardware(f)
		switch act {
		case actOpen:
			opens.ids = append(opens.ids, f.policyID)
			opens.devices = append(opens.devices, f.deviceID)
			opens.subjects = append(opens.subjects, f.subject)
			opens.labels = append(opens.labels, clip(f.label, maxLabel))
			opens.text = append(opens.text, hardwareDetail(f))
			opens.values = append(opens.values, f.value)
		case actUpdate, actResolve:
			c := &updates
			if act == actResolve {
				c = &resolves
			}
			c.ids = append(c.ids, *f.alertID)
			c.text = append(c.text, hardwareDetail(f))
			c.values = append(c.values, f.value)
		}
	}
	if len(opens.ids) > 0 {
		opened, err = insertOpened(ctx, tx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity,
				subject, subject_label, detail, value, last_value, opened_at)
			SELECT p.id, x.device_id, p.name, p.kind, p.threshold, p.minutes, p.severity,
				x.subject, x.label, x.detail, x.value, x.value, $7
			FROM unnest($1::uuid[], $2::uuid[], $3::text[], $4::text[], $5::text[], $6::float8[])
				AS x(policy_id, device_id, subject, label, detail, value)
			JOIN alert_policies p ON p.id = x.policy_id
			ON CONFLICT (policy_id, device_id, subject) WHERE status <> 'resolved' DO NOTHING
			RETURNING id, device_id, (SELECT organization_id FROM devices WHERE id = device_id), kind, severity, name`,
			opens.ids, opens.devices, opens.subjects, opens.labels, opens.text, opens.values, now)
		if err != nil {
			return nil, 0, err
		}
	}
	if len(updates.ids) > 0 {
		if _, err := tx.Exec(ctx, `UPDATE alerts a SET last_value = x.value, detail = x.detail
			FROM unnest($1::uuid[], $2::float8[], $3::text[]) AS x(id, value, detail)
			WHERE a.id = x.id AND a.status <> 'resolved' AND (a.last_value <> x.value OR a.detail <> x.detail)`,
			updates.ids, updates.values, updates.text); err != nil {
			return nil, 0, err
		}
	}
	if len(resolves.ids) > 0 {
		tag, err := tx.Exec(ctx, `UPDATE alerts a SET status = 'resolved', resolved_at = $4, resolution = 'cleared',
				last_value = x.value, detail = x.detail
			FROM unnest($1::uuid[], $2::float8[], $3::text[]) AS x(id, value, detail)
			WHERE a.id = x.id AND a.status <> 'resolved'`,
			resolves.ids, resolves.values, resolves.text, now)
		if err != nil {
			return nil, 0, err
		}
		resolved = int(tag.RowsAffected())
	}
	// A battery that is no longer in its device's report, while the report
	// still has batteries (a section of its own), has been taken out.
	tag, err := tx.Exec(ctx, `UPDATE alerts a SET status = 'resolved', resolved_at = $1, resolution = 'subject_gone'
		WHERE a.kind = 'battery' AND a.status <> 'resolved'
		  AND EXISTS (SELECT 1 FROM device_hardware_items s WHERE s.device_id = a.device_id AND s.kind = 'battery' AND s.item_key = '')
		  AND NOT EXISTS (SELECT 1 FROM device_hardware_items i
			WHERE i.device_id = a.device_id AND i.kind = 'battery' AND left(i.item_key, 64) = a.subject)`, now)
	if err != nil {
		return nil, 0, err
	}
	return opened, resolved + int(tag.RowsAffected()), nil
}

// insertOpened runs an INSERT ... RETURNING id, device_id, organization_id,
// kind, severity, name and returns the alerts it opened.
func insertOpened(ctx context.Context, tx pgx.Tx, sql string, args ...any) ([]OpenedAlert, error) {
	rows, err := tx.Query(ctx, sql, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []OpenedAlert
	for rows.Next() {
		var o OpenedAlert
		if err := rows.Scan(&o.ID, &o.DeviceID, &o.OrganizationID, &o.Kind, &o.Severity, &o.Name); err != nil {
			return nil, err
		}
		out = append(out, o)
	}
	return out, rows.Err()
}
