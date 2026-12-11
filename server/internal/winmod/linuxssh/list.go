package linuxssh

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Backup is one row of ssh_keys as the console sees it: the public record of a backed-up key. It carries no private
// material; the sealed key is a keystore credential, shown only through the reveal path.
type Backup struct {
	ID           uuid.UUID  `json:"id"`
	Kind         string     `json:"kind"`
	KeyType      string     `json:"keyType"`
	Bits         int        `json:"bits"`
	Fingerprint  string     `json:"fingerprint"`
	PublicKey    string     `json:"publicKey"`
	Path         string     `json:"path"`
	LinuxUser    string     `json:"linuxUser"`
	DeviceID     *uuid.UUID `json:"deviceId"`
	DeviceName   string     `json:"deviceName"`
	CredentialID *uuid.UUID `json:"credentialId"`
	SupersededAt *time.Time `json:"supersededAt"`
	CreatedAt    time.Time  `json:"createdAt"`
}

// ListBackups returns a computer's backed-up keys, newest first, or, with organization set, those of the
// organization's other computers (a key to restore onto a rebuilt one) that the caller may harden. It needs
// device.harden on the computer, as the backup actions do.
func (s *Service) ListBackups(ctx context.Context, c access.Caller, device uuid.UUID, organization bool) ([]Backup, error) {
	d, err := devices.Lookup(ctx, s.db, c, device)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDeviceHarden, rbac.Site(d.OrganizationID, d.SiteID)); err != nil {
		return nil, apperr.NotFound()
	}
	where, args := `device_id = $1`, []any{d.ID}
	if organization {
		where, args = `organization_id = $1 AND device_id IS DISTINCT FROM $2`, []any{d.OrganizationID, d.ID}
	}
	out := []Backup{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, kind, key_type, bits, fingerprint_sha256, public_key, path, linux_user, device_id, device_name,
				credential_id, superseded_at, created_at, site_id, organization_id
			FROM ssh_keys WHERE `+where+` AND kind IN ('host', 'user') ORDER BY created_at DESC LIMIT 500`, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var b Backup
			var site, org uuid.UUID
			if err := rows.Scan(&b.ID, &b.Kind, &b.KeyType, &b.Bits, &b.Fingerprint, &b.PublicKey, &b.Path, &b.LinuxUser, &b.DeviceID,
				&b.DeviceName, &b.CredentialID, &b.SupersededAt, &b.CreatedAt, &site, &org); err != nil {
				return err
			}
			if organization && !c.Can(rbac.PermDeviceHarden, rbac.Site(org, site)) {
				continue
			}
			out = append(out, b)
		}
		return rows.Err()
	})
	return out, err
}
