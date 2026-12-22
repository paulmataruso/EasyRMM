package assets

import (
	"context"
	"encoding/json"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/oslife"
)

const unreadReason = "The agent could not read it."

// agentFields is what the agent reports, per field: the device's name and
// the inventory's SMBIOS identifiers. An empty value is unknown until the
// collector says otherwise (ADR-0066).
func agentFields(deviceName string, sys agentproto.SystemInfo) map[string]string {
	return map[string]string{
		"name":          cleanValue(deviceName),
		"manufacturer":  cleanValue(sys.Manufacturer),
		"model":         cleanValue(sys.Model),
		"serial_number": cleanValue(sys.Serial),
	}
}

// suggestKind is the kind the agent's report suggests, which people change.
func suggestKind(sys agentproto.SystemInfo, osDescription string) string {
	switch {
	case sys.Virtualization != "" && sys.Virtualization != "container":
		return "virtual_machine"
	case strings.Contains(strings.ToLower(osDescription), "server"):
		return "server"
	}
	return "workstation"
}

// writeAgentValues stores the agent's values of an asset, rewriting only
// the ones that changed, and refreshes the effective columns when any did.
// The agent's values are the only ones it touches.
func writeAgentValues(ctx context.Context, tx pgx.Tx, assetID, org uuid.UUID, vals map[string]string, force bool) error {
	facts := make(map[string]Fact, len(vals))
	for f, v := range vals {
		facts[f] = Fact{Value: v, State: "reported"}
		if v == "" {
			facts[f] = Fact{State: "unknown", Reason: unreadReason}
		}
	}
	return writeSource(ctx, tx, assetID, org, SourceAgent, facts, force)
}

// Fact is what a source other than a person says of one field: a reported
// value, or why it has none (unknown, unsupported or unavailable).
type Fact struct {
	Value  string
	State  string
	Reason string
}

// WriteSource stores a source's facts of an asset, rewriting only the ones
// that changed, and refreshes the effective columns when any did. It is for
// the server's own sources, which run at the system scope.
func WriteSource(ctx context.Context, tx pgx.Tx, assetID, org uuid.UUID, source string, facts map[string]Fact) error {
	return writeSource(ctx, tx, assetID, org, source, facts, false)
}

func writeSource(ctx context.Context, tx pgx.Tx, assetID, org uuid.UUID, source string, facts map[string]Fact, force bool) error {
	changed := force
	for _, f := range Catalog {
		v, ok := facts[f.Name]
		if !ok {
			continue
		}
		tag, err := tx.Exec(ctx, `INSERT INTO asset_field_values (asset_id, organization_id, field, source, value, state, reason, observed_at)
			VALUES ($1, $2, $3, $7, $4, $5, $6, now())
			ON CONFLICT (asset_id, field, source) DO UPDATE SET value = $4, state = $5, reason = $6, observed_at = now(), recorded_at = now()
			WHERE (asset_field_values.value, asset_field_values.state, asset_field_values.reason) IS DISTINCT FROM ($4, $5, $6)`,
			assetID, org, f.Name, cleanValue(v.Value), v.State, clip(v.Reason, 500), source)
		if err != nil {
			return err
		}
		changed = changed || tag.RowsAffected() > 0
	}
	if !changed {
		return nil
	}
	return refresh(ctx, tx, assetID)
}

func clip(s string, n int) string {
	if r := []rune(s); len(r) > n {
		return string(r[:n])
	}
	return s
}

// osFact is the lifecycle table's answer for a computer's operating system.
func osFact(o agentproto.OSInfo) Fact {
	a := oslife.Lookup(oslife.OS{ID: o.ID, Name: o.Name, Version: o.Version, Kernel: o.Kernel})
	if a.State == oslife.StateReported {
		return Fact{Value: a.Row.EOL, State: a.State, Reason: a.Row.Label + ", table dated " + a.Row.Retrieved}
	}
	return Fact{State: a.State, Reason: a.Reason}
}

// warrantyFacts is what a computer itself says of its warranty, nil when it
// says nothing (not a maker whose tools keep it there, or an older agent).
func warrantyFacts(w *agentproto.WarrantyFact) map[string]Fact {
	if w == nil || w.State == "" {
		return nil
	}
	f := Fact{State: w.State, Reason: w.Reason, Value: w.End}
	if w.State == agentproto.FactRead {
		f.State = "reported"
	}
	if f.State == "reported" {
		f.Reason = w.Tool
	}
	return map[string]Fact{"warranty_expiry": f}
}

// writeReported stores everything a computer's inventory and the lifecycle
// table say of its asset.
func writeReported(ctx context.Context, tx pgx.Tx, assetID, org uuid.UUID, name string, inv agentproto.Inventory, force bool) error {
	if err := writeAgentValues(ctx, tx, assetID, org, agentFields(name, inv.System), force); err != nil {
		return err
	}
	if w := warrantyFacts(inv.Warranty); w != nil {
		if err := WriteSource(ctx, tx, assetID, org, SourceAgent, w); err != nil {
			return err
		}
	}
	return WriteSource(ctx, tx, assetID, org, SourceCatalog, map[string]Fact{"os_eol_date": osFact(inv.OS)})
}

// RefreshCatalog rewrites the lifecycle table's value of every asset with an
// inventory, so that a table a release brought reaches computers whose
// inventory has not changed. It runs in batches at the system scope.
func (s *Service) RefreshCatalog(ctx context.Context) error {
	after := uuid.Nil
	for {
		n := 0
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			rows, err := tx.Query(ctx, `SELECT a.id, a.organization_id, i.data->'os' FROM assets a
				JOIN device_inventory i ON i.device_id = a.device_id
				WHERE a.id > $1 ORDER BY a.id LIMIT 200`, after)
			if err != nil {
				return err
			}
			type one struct {
				id, org uuid.UUID
				os      []byte
			}
			list, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (one, error) {
				var o one
				err := r.Scan(&o.id, &o.org, &o.os)
				return o, err
			})
			if err != nil {
				return err
			}
			for _, o := range list {
				after = o.id
				var info agentproto.OSInfo
				if json.Unmarshal(o.os, &info) != nil || !devscope.Allowed(o.org) {
					continue
				}
				if err := WriteSource(ctx, tx, o.id, o.org, SourceCatalog, map[string]Fact{"os_eol_date": osFact(info)}); err != nil {
					return err
				}
			}
			n = len(list)
			return nil
		})
		if err != nil || n < 200 {
			return err
		}
	}
}

func readInventory(ctx context.Context, tx pgx.Tx, deviceID uuid.UUID) (agentproto.Inventory, bool, error) {
	var data []byte
	err := tx.QueryRow(ctx, `SELECT data FROM device_inventory WHERE device_id = $1`, deviceID).Scan(&data)
	if errors.Is(err, pgx.ErrNoRows) {
		return agentproto.Inventory{}, false, nil
	}
	if err != nil {
		return agentproto.Inventory{}, false, err
	}
	var inv agentproto.Inventory
	if err := json.Unmarshal(data, &inv); err != nil {
		return agentproto.Inventory{}, false, err
	}
	return inv, true, nil
}

// copyAgentValues copies a device's stored inventory into a new asset's
// agent values.
func copyAgentValues(ctx context.Context, tx pgx.Tx, assetID, deviceID uuid.UUID) error {
	var org uuid.UUID
	var name string
	if err := tx.QueryRow(ctx, `SELECT organization_id, name FROM devices WHERE id = $1`, deviceID).Scan(&org, &name); err != nil {
		return err
	}
	inv, ok, err := readInventory(ctx, tx, deviceID)
	if err != nil {
		return err
	}
	if !ok {
		return writeAgentValues(ctx, tx, assetID, org, map[string]string{"name": cleanValue(name)}, false)
	}
	return writeReported(ctx, tx, assetID, org, name, inv, false)
}

// SyncAgent copies what a device's inventory says into its asset
// record, making the record when the device has none: called in the
// transaction that stores the inventory, which runs at the system scope,
// so every statement names the device's organization. It writes only what
// changed. Organizations outside the development scope are left alone.
func SyncAgent(ctx context.Context, tx pgx.Tx, deviceID uuid.UUID, inv agentproto.Inventory) error {
	sys := inv.System
	var org, site uuid.UUID
	var name, osDesc string
	err := tx.QueryRow(ctx, `SELECT organization_id, site_id, name, os_description FROM devices WHERE id = $1`, deviceID).Scan(&org, &site, &name, &osDesc)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if !devscope.Allowed(org) {
		return nil
	}
	var assetID uuid.UUID
	created := false
	err = tx.QueryRow(ctx, `SELECT id FROM assets WHERE device_id = $1`, deviceID).Scan(&assetID)
	if errors.Is(err, pgx.ErrNoRows) {
		created = true
		err = tx.QueryRow(ctx, `INSERT INTO assets (organization_id, site_id, device_id, kind, status) VALUES ($1, $2, $3, $4, 'in_use') RETURNING id`,
			org, site, deviceID, suggestKind(sys, osDesc)).Scan(&assetID)
	}
	if err != nil {
		return err
	}
	return writeReported(ctx, tx, assetID, org, name, inv, created)
}

// Backfill makes asset records for devices that have an inventory and no
// record, in batches of 100 in short transactions at the system scope.
// It is called at start; once every device has a record it costs one query.
func (s *Service) Backfill(ctx context.Context) error {
	for {
		var n int
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			rows, err := tx.Query(ctx, `SELECT i.device_id FROM device_inventory i
				WHERE NOT EXISTS (SELECT 1 FROM assets a WHERE a.device_id = i.device_id)
				AND EXISTS (SELECT 1 FROM devices d WHERE d.id = i.device_id) ORDER BY i.device_id LIMIT 100`)
			if err != nil {
				return err
			}
			ids, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
			if err != nil {
				return err
			}
			for _, id := range ids {
				inv, _, err := readInventory(ctx, tx, id)
				if err != nil {
					return err
				}
				if err := SyncAgent(ctx, tx, id, inv); err != nil {
					return err
				}
			}
			// A batch of devices the development scope holds back makes no
			// progress: stop rather than read it again.
			var made int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM assets WHERE device_id = ANY ($1)`, ids).Scan(&made); err != nil {
				return err
			}
			if made == len(ids) {
				n = len(ids)
			}
			return nil
		})
		if err != nil {
			return err
		}
		if n < 100 {
			return nil
		}
	}
}
