package logstore

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// How logging stands on a device (ADR-0060, Status): the last run of Configure
// logging item by item, and the state of the authentication log's file source.

// DeviceStatus is what the console shows of it. Reported is nil for a device
// that has sent none.
type DeviceStatus struct {
	Reported  *time.Time                   `json:"reportedAt,omitempty"`
	Configure *agentproto.ConfigureStatus  `json:"configure,omitempty"`
	File      *agentproto.FileSourceStatus `json:"file,omitempty"`
	// Collection is set where collection is on and cannot run on the device.
	Collection *agentproto.CollectionStatus `json:"collection,omitempty"`
	Sources    []agentproto.SourceStatus    `json:"sources,omitempty"`
	Readers    []agentproto.ReaderStatus    `json:"readers,omitempty"`
	Dropped    int64                        `json:"dropped,omitempty"`
}

var (
	configureModes = map[string]bool{agentproto.ConfigureConfigured: true, agentproto.ConfigureUndone: true}
	fileStates     = map[string]bool{agentproto.FileReading: true, agentproto.FileNotNeeded: true, agentproto.FileMissing: true}
)

// clip bounds a text from a device, cut at a character and with control
// characters removed.
func clip(s string, n int) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, strings.ToValidUTF8(s, ""))
	if len(s) > n {
		s = s[:n]
		for !utf8.ValidString(s) {
			s = s[:len(s)-1]
		}
	}
	return s
}

// cleanStatus keeps only what the console may show, bounded; nothing a device
// says about itself is stored as it came. It returns nil for a status with
// nothing valid in it.
func cleanStatus(in *agentproto.CollectedStatus, now time.Time) *DeviceStatus {
	if in == nil {
		return nil
	}
	out := &DeviceStatus{}
	if c := in.Configure; c != nil && configureModes[c.Mode] {
		cs := &agentproto.ConfigureStatus{Mode: c.Mode, At: c.At.UTC()}
		if cs.At.After(now.Add(MaxClockSkew)) {
			cs.At = now
		}
		for _, i := range c.Items {
			if len(cs.Items) == agentproto.MaxStatusItems {
				break
			}
			if id := clip(i.ID, 100); id != "" {
				cs.Items = append(cs.Items, agentproto.ConfigureItem{ID: id, Status: clip(i.Status, 40), Detail: clip(i.Detail, agentproto.MaxStatusDetail)})
			}
		}
		out.Configure = cs
	}
	if f := in.File; f != nil && fileStates[f.State] {
		out.File = &agentproto.FileSourceStatus{State: f.State, Detail: clip(f.Detail, agentproto.MaxStatusDetail)}
	}
	if c := in.Collection; c != nil && c.State == agentproto.CollectionUnavailable {
		out.Collection = &agentproto.CollectionStatus{State: c.State, Detail: clip(c.Detail, agentproto.MaxStatusDetail)}
	}
	for _, v := range in.Sources {
		if len(out.Sources) == agentproto.MaxStatusItems {
			break
		}
		if sourceRE.MatchString(v.Source) {
			last := v.LastEvent.UTC()
			if last.After(now.Add(MaxClockSkew)) {
				last = now
			}
			out.Sources = append(out.Sources, agentproto.SourceStatus{Source: v.Source, LastEvent: last, DelaySeconds: max(0, v.DelaySeconds), Events: max(0, v.Events)})
		}
	}
	for _, v := range in.Readers {
		if len(out.Readers) == agentproto.MaxStatusItems {
			break
		}
		if r := clip(v.Reader, 100); r != "" {
			out.Readers = append(out.Readers, agentproto.ReaderStatus{Reader: r, Failures: max(0, v.Failures)})
		}
	}
	out.Dropped = max(0, in.Dropped)
	if out.Configure == nil && out.File == nil && out.Collection == nil && len(out.Sources) == 0 && len(out.Readers) == 0 && out.Dropped == 0 {
		return nil
	}
	return out
}

// recordStatus keeps the device's last status.
func recordStatus(ctx context.Context, tx pgx.Tx, d Device, in *agentproto.CollectedStatus, now time.Time) error {
	st := cleanStatus(in, now)
	if st == nil {
		return nil
	}
	raw, err := json.Marshal(st)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `INSERT INTO log_device_status (device_id, organization_id, site_id, status, reported_at) VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (device_id) DO UPDATE SET organization_id = $2, site_id = $3, status = $4, reported_at = $5`,
		d.ID, d.Organization, d.Site, raw, now.UTC())
	return err
}

// Status reads a device's last status, row-level security applying the scope.
func (s *Store) Status(ctx context.Context, scope database.Scope, device uuid.UUID) (*DeviceStatus, error) {
	if !s.Ready() {
		return nil, ErrUnavailable
	}
	out := &DeviceStatus{}
	err := s.db.ReadTx(ctx, scope, func(tx pgx.Tx) error {
		var raw []byte
		var at time.Time
		err := tx.QueryRow(ctx, `SELECT status, reported_at FROM log_device_status WHERE device_id = $1`, device).Scan(&raw, &at)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if err := json.Unmarshal(raw, out); err != nil {
			return err
		}
		out.Reported = &at
		return nil
	})
	if err != nil {
		return nil, s.unavailable(ctx, err)
	}
	return out, nil
}

// Status returns how logging stands on a device, for someone who may view its
// logs.
func (s *Service) Status(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*DeviceStatus, error) {
	if !s.Available() {
		return nil, ErrUnavailable
	}
	if _, _, err := s.lookup(ctx, c, deviceID); err != nil {
		return nil, err
	}
	return s.store.Status(ctx, c.Scope, deviceID)
}
