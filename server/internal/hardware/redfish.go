package hardware

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// A management controller's reading over Redfish (ADR-0098) is stored under
// the device the controller belongs to. Its temperatures, fans and power
// supplies become the same hardware items as the in-band readers' (kinds
// sensor and psu), with the chip "redfish" and the source "redfish", judged by
// the same rules, so the console and the alerts need nothing new; its log
// entries become hardware events, each entry id kept once.

// redfishChip is the sensor chip name that marks an item as read over Redfish.
const redfishChip = "redfish"

// redfishSeverity maps a log entry's severity to the stored ones; anything
// else is unknown, never ok.
func redfishSeverity(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "ok":
		return "ok"
	case "warning":
		return "warning"
	case "critical":
		return "critical"
	}
	return "unknown"
}

// JudgeRedfish judges a reading's items as RecordRedfish stores them, and
// maps its events' severities, for a record that has no device to hold them
// (a standalone server-hardware record).
func JudgeRedfish(rep *agentproto.RedfishReport) (items []Item, severities []string) {
	if rep == nil || rep.State != agentproto.FactRead {
		return nil, nil
	}
	for _, e := range rep.Events {
		severities = append(severities, redfishSeverity(e.Severity))
	}
	return redfishItems(rep), severities
}

// redfishItems judges what a reading carries. A reading that was not read
// carries no items (the old ones stay, and the section says why in the
// controller's own row, written by the caller).
func redfishItems(rep *agentproto.RedfishReport) []Item {
	var items []Item
	seen := map[string]bool{}
	for i, s := range rep.Sensors {
		if i == agentproto.MaxSensors {
			break
		}
		s.Chip = redfishChip
		it := judgeSensor(s)
		if seen[it.Key] {
			continue
		}
		seen[it.Key] = true
		items = append(items, it)
	}
	for i, p := range rep.Supplies {
		if i == agentproto.MaxSupplies {
			break
		}
		p.Source = agentproto.SourceRedfish
		it := judgeSupply(p)
		if seen[it.Kind+it.Key] {
			continue
		}
		seen[it.Kind+it.Key] = true
		items = append(items, it)
	}
	for i, p := range rep.Parts {
		if i == agentproto.MaxRedfishParts {
			break
		}
		it, ok := judgePart(p)
		if !ok || seen[it.Kind+it.Key] {
			continue
		}
		seen[it.Kind+it.Key] = true
		items = append(items, it)
	}
	return items
}

var partKinds = map[string]string{
	agentproto.PartController: KindBMCController, agentproto.PartVolume: KindBMCVolume, agentproto.PartDrive: KindBMCDrive,
	agentproto.PartMemory: KindBMCMemory, agentproto.PartBattery: KindBMCBattery,
}

// lifeLeftWarning is the media life left, in percent, at or under which a
// drive is a warning.
const lifeLeftWarning = 10

// judgePart judges one part the controller reported: its health word maps to
// healthy, warning or failing, and anything else (no word, or one not known) is
// unknown, never healthy. A drive that predicts its failure is failing.
func judgePart(p agentproto.RedfishPart) (Item, bool) {
	kind := partKinds[p.Kind]
	label := txt(p.Name)
	id := txt(p.ID)
	if kind == "" || (label == "" && id == "") {
		return Item{}, false
	}
	if id == "" {
		id = label
	}
	if label == "" {
		label = id
	}
	it := Item{Kind: kind, Key: "redfish:" + id, Label: label, Facts: map[string]any{"source": "redfish"}}
	if p.Model != "" {
		it.Facts["model"] = txt(p.Model)
	}
	if p.CapacityBytes > 0 {
		it.Facts["capacityBytes"] = p.CapacityBytes
	}
	if p.Detail != "" {
		it.Facts["detail"] = txt(p.Detail)
	}
	if p.LifeLeftPercent != nil && *p.LifeLeftPercent >= 0 && *p.LifeLeftPercent <= 100 {
		it.Facts["lifeLeftPercent"] = *p.LifeLeftPercent
	}
	switch strings.ToLower(strings.TrimSpace(p.Health)) {
	case "ok":
		it.State = StateHealthy
	case "warning":
		it.State, it.Detail = StateWarning, "The controller reports a warning."
	case "critical":
		it.State, it.Detail = StateFailing, "The controller reports a critical status."
	default:
		it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
	}
	if p.Kind == agentproto.PartDrive {
		switch {
		case p.FailurePredicted:
			it.State, it.Detail = StateFailing, "The drive predicts that it will fail."
			it.Facts["failurePredicted"] = true
		case p.LifeLeftPercent != nil && *p.LifeLeftPercent <= lifeLeftWarning && it.State == StateHealthy:
			it.State, it.Detail = StateWarning, "The drive's media has 10% of its life left or less."
		}
	}
	return it, true
}

// RecordRedfish stores one reading of a controller for a device: it replaces
// the device's Redfish items (and leaves the in-band ones alone) and adds the
// log entries it has not seen. It returns how many entries were new. A reading
// that was not read changes nothing.
func (s *Service) RecordRedfish(ctx context.Context, deviceID uuid.UUID, rep *agentproto.RedfishReport) (newEvents int, err error) {
	if rep == nil || rep.State != agentproto.FactRead {
		return 0, nil
	}
	items := redfishItems(rep)
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var now time.Time
		if err := tx.QueryRow(ctx, `SELECT now()`).Scan(&now); err != nil {
			return err
		}
		var b pgx.Batch
		b.Queue(`DELETE FROM device_hardware_items WHERE device_id = $1 AND
			((kind = 'sensor' AND item_key LIKE '%:redfish/%') OR (kind = 'psu' AND item_key LIKE 'redfish:%')
			 OR kind IN ('bmc_controller', 'bmc_volume', 'bmc_drive', 'bmc_memory', 'bmc_battery'))`, deviceID)
		for _, it := range items {
			facts, err := json.Marshal(it.Facts)
			if err != nil {
				return err
			}
			b.Queue(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, metric, received_at)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) ON CONFLICT DO NOTHING`,
				deviceID, it.Kind, it.Key, it.Label, it.State, it.Reason, it.Detail, facts, it.Metric, now)
		}
		queueSamples(&b, deviceID, items, now)
		eventsFrom := b.Len()
		for i, e := range rep.Events {
			if i == agentproto.MaxRedfishEvents {
				break
			}
			if e.ID == "" || e.Created.IsZero() {
				continue
			}
			b.Queue(`INSERT INTO device_hardware_events (device_id, source, entry_id, severity, created_at, code, message, received_at)
				VALUES ($1, 'redfish', $2, $3, $4, $5, $6, $7) ON CONFLICT DO NOTHING`,
				deviceID, txt(e.ID), redfishSeverity(e.Severity), e.Created, txt(e.Code), msg(e.Message), now)
		}
		br := tx.SendBatch(ctx, &b)
		defer br.Close()
		for i := range b.Len() {
			tag, err := br.Exec()
			if err != nil {
				return err
			}
			if i >= eventsFrom && tag.RowsAffected() == 1 {
				newEvents++
			}
		}
		return nil
	})
	if err != nil {
		return 0, fmt.Errorf("hardware: storing a Redfish reading: %w", err)
	}
	return newEvents, nil
}

func msg(s string) string {
	if len(s) > 500 {
		return s[:500]
	}
	return s
}
