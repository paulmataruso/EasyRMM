package linuxssh

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

var fingerprintPattern = regexp.MustCompile(`^SHA256:[A-Za-z0-9+/]{43}$`)

var absPath = regexp.MustCompile(`^/[A-Za-z0-9_./-]{1,255}$`)

func parseTime(s string) (time.Time, error) { return time.Parse(time.RFC3339, s) }

// rawData is the data of the result line of a run's output, as the agent printed it: the only place sealed bytes are
// read, in the transaction that records the result. The run's output is emptied right after the hooks.
func rawData(stdout string) (json.RawMessage, error) {
	data, err := lastResult(stdout)
	if err != nil {
		return nil, err
	}
	return data, nil
}

// NormalizeKeyType gives the short name of a key type: an agent before rc.40 sent the SSH wire name (ssh-ed25519,
// ecdsa-sha2-nistp256, ssh-rsa), later ones the short name. A name that is neither is returned as it is.
func NormalizeKeyType(t string) string {
	switch t {
	case "ssh-ed25519":
		return "ed25519"
	case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
		return "ecdsa"
	case "ssh-rsa", "rsa-sha2-256", "rsa-sha2-512":
		return "rsa"
	}
	return t
}

func validKeyType(t string) bool { return t == "ed25519" || t == "ecdsa" || t == "rsa" }

// checkSealed refuses a sealed key whose parts do not fit together: the public key must parse and have the
// fingerprint the agent says, the paths and accounts must be of the kind, and the sealed form must decode.
func checkSealed(k SealedKey, kind string) (enc, ct []byte, credential uuid.UUID, err error) {
	bad := func(what string) error {
		return &jobs.RefusedError{Reason: "linux_ssh: a sealed key is not valid: " + what}
	}
	if !fingerprintPattern.MatchString(k.Fingerprint) {
		return nil, nil, uuid.Nil, bad("fingerprint")
	}
	pub, _, _, rest, perr := ssh.ParseAuthorizedKey([]byte(k.PublicKey))
	if perr != nil || len(rest) > 0 || ssh.FingerprintSHA256(pub) != k.Fingerprint {
		return nil, nil, uuid.Nil, bad("public key")
	}
	if !validKeyType(NormalizeKeyType(k.KeyType)) {
		return nil, nil, uuid.Nil, bad("type")
	}
	if kind == "host" && !strings.HasPrefix(k.Path, "/etc/ssh/ssh_host_") {
		return nil, nil, uuid.Nil, bad("path")
	}
	if kind == "user" && (!absPath.MatchString(k.Path) || !accountName.MatchString(k.LinuxUser)) {
		return nil, nil, uuid.Nil, bad("path or account")
	}
	if credential, err = uuid.Parse(k.CredentialID); err != nil {
		return nil, nil, uuid.Nil, bad("credential ID")
	}
	if _, err = uuid.Parse(k.KeyID); err != nil {
		return nil, nil, uuid.Nil, bad("key ID")
	}
	if enc, err = base64.StdEncoding.DecodeString(k.Enc); err != nil || len(enc) == 0 {
		return nil, nil, uuid.Nil, bad("sealed key")
	}
	if ct, err = base64.StdEncoding.DecodeString(k.CT); err != nil || len(ct) == 0 {
		return nil, nil, uuid.Nil, bad("sealed key")
	}
	return enc, ct, credential, nil
}

// keepKeys stores the keys an action sealed: each as a keystore credential (kind ssh_host_key or ssh_key, sealed on
// the computer, so the server never held it), and as a versioned row of ssh_keys. A key that is backed up again at
// the same place with the same fingerprint stores nothing new. A new key at a place marks the older rows there
// superseded; they and their credentials stay, so a regenerated host key can be put back.
func (s *Service) keepKeys(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent, kind, origin string) error {
	raw, err := rawData(ev.Stdout)
	if err != nil {
		return err
	}
	var res struct {
		User   string      `json:"user"`
		Sealed []SealedKey `json:"sealed"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return err
	}
	var device string
	if err := tx.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, ev.DeviceID).Scan(&device); err != nil {
		return err
	}
	credKind := "ssh_key"
	if kind == "host" {
		credKind = "ssh_host_key" //nolint:gosec // a credential kind's name, not a credential
	}
	sys := access.System("linuxssh")
	for _, k := range res.Sealed {
		k.LinuxUser = res.User
		k.KeyType = NormalizeKeyType(k.KeyType)
		enc, ct, credential, err := checkSealed(k, kind)
		if err != nil {
			return err
		}
		var existing *uuid.UUID
		err = tx.QueryRow(ctx, `SELECT credential_id FROM ssh_keys WHERE device_id = $1 AND path = $2 AND fingerprint_sha256 = $3`,
			ev.DeviceID, k.Path, k.Fingerprint).Scan(&existing)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		stored := existing
		if stored == nil {
			keyID, _ := uuid.Parse(k.KeyID)
			site := ev.SiteID
			name := "SSH key " + k.Fingerprint
			if kind == "host" {
				name = "SSH host key " + k.Fingerprint
			}
			if _, err := s.ks.StoreSealedCredential(ctx, sys, keystore.SealedCredential{
				ID: credential, Org: ev.OrgID, Site: &site, Name: name, Kind: credKind,
				Sealed:  keystore.SealedSecret{KeyID: keyID, Enc: enc, CT: ct},
				Details: map[string]any{"deviceId": ev.DeviceID.String(), "fingerprint": k.Fingerprint, "origin": origin},
			}); err != nil {
				return err
			}
			stored = &credential
		}
		if err := s.putKey(ctx, tx, ev, device, kind, origin, k, stored); err != nil {
			return err
		}
	}
	return nil
}

// putKey records a key at a place on a computer, marking the others there superseded.
func (s *Service) putKey(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent, device, kind, origin string, k SealedKey, credential *uuid.UUID) error {
	if _, err := tx.Exec(ctx, `UPDATE ssh_keys SET superseded_at = now()
		WHERE device_id = $1 AND kind = $2 AND path = $3 AND fingerprint_sha256 <> $4 AND superseded_at IS NULL`,
		ev.DeviceID, kind, k.Path, k.Fingerprint); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO ssh_keys (id, organization_id, site_id, device_id, device_name, kind, credential_id, key_type, bits,
			fingerprint_sha256, public_key, comment, linux_user, path, origin, created_by)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, 'linux_ssh')
		ON CONFLICT (device_id, path, fingerprint_sha256) WHERE device_id IS NOT NULL
		DO UPDATE SET credential_id = coalesce(ssh_keys.credential_id, EXCLUDED.credential_id), superseded_at = NULL, device_name = EXCLUDED.device_name`,
		uuid.New(), ev.OrgID, ev.SiteID, ev.DeviceID, device, kind, credential, k.KeyType, k.Bits,
		k.Fingerprint, k.PublicKey, trim(k.Comment, 80), k.LinuxUser, k.Path, origin)
	return err
}

func trim(s string, n int) string {
	if r := []rune(s); len(r) > n {
		return string(r[:n])
	}
	return s
}

// keepRestored records a key written back to a computer: the computer now has the restored key at its place, and the
// key it had there is superseded. The restored key keeps its sealed credential (a copy of the backup row, for a key
// that came from another computer).
func (s *Service) keepRestored(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent, action string) error {
	var params map[string]any
	if err := json.Unmarshal(ev.Params, &params); err != nil {
		return err
	}
	src, err := uuid.Parse(str(params["keyId"]))
	if err != nil {
		return nil //nolint:nilerr // a restore without a key ID has nothing to keep
	}
	var device string
	if err := tx.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, ev.DeviceID).Scan(&device); err != nil {
		return err
	}
	var (
		k          SealedKey
		kind       string
		credential *uuid.UUID
	)
	err = tx.QueryRow(ctx, `SELECT kind, credential_id, key_type, bits, fingerprint_sha256, public_key, comment, linux_user, path
		FROM ssh_keys WHERE id = $1`, src).Scan(&kind, &credential, &k.KeyType, &k.Bits, &k.Fingerprint, &k.PublicKey, &k.Comment, &k.LinuxUser, &k.Path)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if action == ActUserKeyRestore {
		// A user key is written under the account's own .ssh on this computer.
		k.LinuxUser = str(params["user"])
	}
	var res Restored
	if err := json.Unmarshal(ev.Result.Data, &res); err == nil && res.Path != "" {
		k.Path = res.Path
	}
	return s.putKey(ctx, tx, ev, device, kind, "restored", k, credential)
}
