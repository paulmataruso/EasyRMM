package inventory

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
)

// Categories of a recorded change.
const (
	CategoryHardware = "hardware"
	CategorySoftware = "software"
	CategoryOS       = "os"
	CategoryNetwork  = "network"
)

// Limits of the history.
const (
	// MaxHistoryPage is the most changes one read returns.
	MaxHistoryPage = 1000
	// maxChangesPerUpload caps the rows one category stores for one upload, so a
	// reinstall that rewrites every package cannot flood the table.
	maxChangesPerUpload = 500
	// historyRetention is how long changes are kept.
	historyRetention = 365 * 24 * time.Hour
)

// Change is one field that changed on a device. OldValue is nil when the
// field was added, NewValue nil when it was removed.
type Change struct {
	At       time.Time `json:"at"`
	Category string    `json:"category"`
	Field    string    `json:"field"`
	OldValue *string   `json:"oldValue"`
	NewValue *string   `json:"newValue"`
}

// RecordChanges compares a category's fields before and after an upload and
// inserts a row for each that differs. A field missing from oldFields was
// added; one missing from newFields was removed. It returns how many rows it
// stored.
func RecordChanges(ctx context.Context, tx pgx.Tx, deviceID uuid.UUID, category string, oldFields, newFields map[string]string) (int, error) {
	var names []string
	var olds, news []*string
	for _, k := range sortedKeys(oldFields, newFields) {
		o, hadOld := oldFields[k]
		n, hadNew := newFields[k]
		if hadOld && hadNew && o == n {
			continue
		}
		if len(names) == maxChangesPerUpload {
			break
		}
		names = append(names, k)
		olds, news = append(olds, optional(o, hadOld)), append(news, optional(n, hadNew))
	}
	if len(names) == 0 {
		return 0, nil
	}
	_, err := tx.Exec(ctx, `INSERT INTO inventory_snapshots (device_id, category, field_name, old_value, new_value)
		SELECT $1, $2, f, o, n FROM unnest($3::text[], $4::text[], $5::text[]) AS c (f, o, n)`,
		deviceID, category, names, olds, news)
	if err != nil {
		return 0, fmt.Errorf("inventory: recording changes: %w", err)
	}
	return len(names), nil
}

func optional(s string, ok bool) *string {
	if !ok {
		return nil
	}
	s = Text(s, 1000)
	return &s
}

func sortedKeys(a, b map[string]string) []string {
	keys := make([]string, 0, len(a)+len(b))
	for k := range a {
		keys = append(keys, k)
	}
	for k := range b {
		if _, ok := a[k]; !ok {
			keys = append(keys, k)
		}
	}
	slices.Sort(keys)
	return keys
}

// GetHistory returns a device's changes since a time (all, when zero),
// newest first, at most limit. The caller needs device.view on the device.
func (s *Service) GetHistory(ctx context.Context, c access.Caller, deviceID uuid.UUID, since time.Time, limit int) ([]Change, error) {
	if _, err := devices.Lookup(ctx, s.db, c, deviceID); err != nil {
		return nil, err
	}
	limit = min(max(limit, 1), MaxHistoryPage)
	if since.IsZero() {
		since = time.Unix(0, 0)
	}
	out := []Change{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT snapshot_at, category, field_name, old_value, new_value FROM inventory_snapshots
			WHERE device_id = $1 AND snapshot_at >= $2 ORDER BY snapshot_at DESC, id DESC LIMIT $3`,
			deviceID, since, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var ch Change
			if err := rows.Scan(&ch.At, &ch.Category, &ch.Field, &ch.OldValue, &ch.NewValue); err != nil {
				return err
			}
			out = append(out, ch)
		}
		return rows.Err()
	})
	return out, err
}

// purgeHistory removes changes past retention.
func purgeHistory(ctx context.Context, tx pgx.Tx) error {
	_, err := tx.Exec(ctx, `DELETE FROM inventory_snapshots WHERE snapshot_at < now() - $1::interval`,
		fmt.Sprintf("%d seconds", int64(historyRetention.Seconds())))
	return err
}

func hardwareFields(inv agentproto.Inventory) map[string]string {
	f := map[string]string{
		"Manufacturer":  inv.System.Manufacturer,
		"Model":         inv.System.Model,
		"Serial number": inv.System.Serial,
		"BIOS version":  inv.System.BIOSVersion,
		"CPU":           inv.CPU.Model,
		"CPU cores":     fmt.Sprint(inv.CPU.Cores),
		"CPU threads":   fmt.Sprint(inv.CPU.Threads),
		"RAM":           gigabytes(inv.Memory),
	}
	for _, d := range inv.Disks {
		f["Disk "+d.Name] = strings.TrimSpace(d.Model + " " + gigabytes(d.SizeBytes))
	}
	return f
}

func osFields(inv agentproto.Inventory) map[string]string {
	return map[string]string{
		"Operating system": inv.OS.Name, "OS version": inv.OS.Version, "Kernel": inv.OS.Kernel, "Time zone": inv.OS.Timezone,
	}
}

func networkFields(inv agentproto.Inventory) map[string]string {
	f := map[string]string{
		"Gateways":    strings.Join(inv.Gateways, ", "),
		"DNS servers": strings.Join(inv.DNS, ", "),
	}
	for _, i := range inv.Interfaces {
		f["Interface "+i.Name+" addresses"] = strings.Join(i.Addresses, ", ")
		f["Interface "+i.Name+" MAC"] = i.MAC
	}
	return f
}

// packageFields maps each package (by name and architecture) to its version.
func packageFields(pkgs []agentproto.Package) map[string]string {
	f := make(map[string]string, len(pkgs))
	for _, p := range pkgs {
		k := p.Name
		if p.Arch != "" {
			k += " (" + p.Arch + ")"
		}
		f[k] = p.Version
	}
	return f
}

// gigabytes renders a size as the history shows it, such as "16 GB".
func gigabytes(b uint64) string {
	if b == 0 {
		return ""
	}
	gb := float64(b) / (1 << 30)
	if gb < 10 {
		return fmt.Sprintf("%.1f GB", gb)
	}
	return fmt.Sprintf("%.0f GB", gb)
}

// recordInventoryChanges compares an upload with what was stored and records
// the differences. A device's first upload is its baseline: prev is nil and
// nothing is recorded.
func recordInventoryChanges(ctx context.Context, tx pgx.Tx, deviceID uuid.UUID, prev *agentproto.Inventory, prevPkgs []agentproto.Package, cur agentproto.Inventory, curPkgs []agentproto.Package) error {
	if prev == nil {
		return nil
	}
	for _, c := range []struct {
		category string
		old, new map[string]string
	}{
		{CategoryHardware, hardwareFields(*prev), hardwareFields(cur)},
		{CategoryOS, osFields(*prev), osFields(cur)},
		{CategoryNetwork, networkFields(*prev), networkFields(cur)},
		{CategorySoftware, packageFields(prevPkgs), packageFields(curPkgs)},
	} {
		if _, err := RecordChanges(ctx, tx, deviceID, c.category, c.old, c.new); err != nil {
			return err
		}
	}
	return nil
}
