package wallpaper

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/png"
	"net/netip"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
)

// PreviewInput asks for the picture a design gives a device.
type PreviewInput struct {
	Document *wallpaperdesign.Design `json:"document"`
	Width    int                     `json:"width"`
	Height   int                     `json:"height"`
	DeviceID uuid.UUID               `json:"deviceId"`
}

// Preview is the picture, drawn by the code the agent draws with, and the
// fields the server has no value for (the agent reads them on the device).
type Preview struct {
	PNG     []byte   `json:"png"`
	Missing []string `json:"missing"`
}

// Preview draws a saved design's document, as edited, with a device's facts.
// It changes nothing.
func (s *Service) Preview(ctx context.Context, c access.Caller, design string, in PreviewInput) (*Preview, error) {
	if err := mayEdit(c); err != nil {
		return nil, err
	}
	if _, err := encode(in.Document); err != nil {
		return nil, err
	}
	if in.Width < 320 || in.Width > 1920 || in.Height < 240 || in.Height > 1600 {
		return nil, apperr.Invalid("width", "Ask for a preview between 320 by 240 and 1920 by 1600.")
	}
	d, err := devices.Lookup(ctx, s.db, c, in.DeviceID)
	if err != nil {
		return nil, err
	}
	facts, err := s.facts(ctx, c, d)
	if err != nil {
		return nil, err
	}
	pictures := map[string]image.Image{}
	if uid, perr := uuid.Parse(design); perr == nil {
		err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			for _, sha := range in.Document.Assets() {
				a, err := asset(ctx, tx, uid, sha)
				if errors.Is(err, apperr.ErrNotFound) {
					continue
				}
				if err != nil {
					return err
				}
				if pictures[sha], _, err = image.Decode(bytes.NewReader(a.Data)); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	out := &Preview{Missing: []string{}}
	for _, f := range wallpaperdesign.Fields {
		if facts[f] == "" {
			out.Missing = append(out.Missing, f)
		}
	}
	var b bytes.Buffer
	if err := png.Encode(&b, wallpaperdesign.Render(in.Document, pictures, facts, in.Width, in.Height)); err != nil {
		return nil, err
	}
	out.PNG = b.Bytes()
	return out, nil
}

// facts are what the server knows of a device, under the names a design uses.
func (s *Service) facts(ctx context.Context, c access.Caller, d *devices.Device) (map[string]string, error) {
	name := d.Hostname
	if name == "" {
		name = d.Name
	}
	technician := "A technician"
	out := map[string]string{"device.name": name, "device.os": d.OSDescription, "org.name": d.OrganizationName, "site.name": d.SiteName,
		"date": time.Now().Format("2006-01-02")}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if c.Principal != nil {
			err := tx.QueryRow(ctx, `SELECT display_name FROM users WHERE id = $1`, c.Principal.UserID).Scan(&technician)
			if err != nil && !errors.Is(err, pgx.ErrNoRows) {
				return err
			}
		}
		var uptime int64
		err := tx.QueryRow(ctx, `SELECT uptime_seconds FROM device_metrics WHERE device_id = $1`, d.ID).Scan(&uptime)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		out["device.uptime"] = agentproto.FormatUptime(time.Duration(uptime) * time.Second)
		var raw []byte
		err = tx.QueryRow(ctx, `SELECT data FROM device_inventory WHERE device_id = $1`, d.ID).Scan(&raw)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		var inv agentproto.Inventory
		if err := json.Unmarshal(raw, &inv); err != nil {
			return err
		}
		out["device.serial"], out["device.model"] = inv.System.Serial, inv.System.Model
		out["device.ip"] = addresses(inv.Interfaces)
		return nil
	})
	out["technician.name"] = technician
	return out, err
}

// addresses are the IPv4 addresses the agent would show: of interfaces that
// are up, without loopback and link-local ones, at most four.
func addresses(ifs []agentproto.Interface) string {
	var out []string
	for _, i := range ifs {
		if !i.Up {
			continue
		}
		for _, a := range i.Addresses {
			p, err := netip.ParsePrefix(a)
			if err == nil && p.Addr().Is4() && !p.Addr().IsLoopback() && !p.Addr().IsLinkLocalUnicast() && len(out) < 4 {
				out = append(out, p.Addr().String())
			}
		}
	}
	return strings.Join(out, ", ")
}
