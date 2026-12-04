package remote

import (
	"context"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/meshcentral"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// Replacing MeshCentral's keys (ADR-0057, "Amended 2026-12-03": from the
// console). The login key and the session key are credentials EasyRMM shares
// with MeshCentral. A replacement makes new ones, keeps the old ones sealed
// as "previous" until a person finishes or rolls back, writes MeshCentral's
// configuration (its container restarts itself when the file changes) and
// gives the running server the new login key, all without a server restart.

const (
	previousSetting = "meshcentral.secrets.previous" //nolint:gosec // a settings key, not a credential
	previousAAD     = "setting:" + previousSetting
	rekeyLock       = "meshcentral.secrets.rekey"
)

// PreviousSetting names the settings row that holds the keys a replacement
// replaced, until it is finished or rolled back, and PreviousAAD is what it
// is sealed with (the encryption key's rotation reads both).
const (
	PreviousSetting = previousSetting
	PreviousAAD     = previousAAD
)

// Errors of a replacement.
var (
	ErrRekeyPending    = apperr.Conflict("remote_keys_pending", "The last replacement is not finished. Finish it, or roll it back, before replacing the keys again.")
	ErrRekeyNone       = apperr.Conflict("remote_keys_no_replacement", "No replacement is waiting to be finished or rolled back.")
	ErrRekeyNotWorking = apperr.Conflict("remote_keys_not_working", "MeshCentral has not accepted the new keys yet. Wait for remote access to reconnect, or roll the replacement back.")
	// ErrRekeyNotApplied is returned when the new keys are saved but writing
	// MeshCentral's configuration failed. Applying again is safe.
	ErrRekeyNotApplied = apperr.Unavailable("remote_keys_not_applied", "The new keys are saved but MeshCentral's configuration could not be written. Apply them again.")
)

// KeyUser is something that signs with the login key and must follow a
// replacement: the control client, the file downloader, the session service.
type KeyUser interface{ SetLoginKey(key []byte) }

// RekeyOptions are what Replacer needs.
type RekeyOptions struct {
	DB     *database.DB
	Sealer *secrets.Sealer
	Audit  *audit.Logger
	// Current is the secrets the server started with.
	Current *Secrets
	// Write writes MeshCentral's configuration for the secrets given.
	Write func(*Secrets) error
	// Connected reports whether the control connection to MeshCentral is open.
	Connected func() bool
	Users     []KeyUser
	Now       func() time.Time
}

// Replacer replaces MeshCentral's keys.
type Replacer struct {
	o   RekeyOptions
	mu  sync.Mutex
	cur *Secrets
}

// NewReplacer makes the replacer.
func NewReplacer(o RekeyOptions) *Replacer {
	if o.Now == nil {
		o.Now = time.Now
	}
	return &Replacer{o: o, cur: o.Current}
}

// RekeyStatus is what the console shows.
type RekeyStatus struct {
	// Pending is true while a replacement waits to be finished or rolled back.
	Pending bool
	// ReplacedAt is when the pending replacement was made.
	ReplacedAt *time.Time
	// Connected is true while the server's control connection to MeshCentral is
	// open, which proves MeshCentral accepts the keys.
	Connected bool
}

type previousRow struct {
	Sealed string    `json:"sealed"`
	At     time.Time `json:"at"`
}

// Status says whether a replacement is waiting.
func (r *Replacer) Status(ctx context.Context) (RekeyStatus, error) {
	st := RekeyStatus{Connected: r.o.Connected != nil && r.o.Connected()}
	err := r.o.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		p, err := readPrevious(ctx, tx)
		if p != nil {
			st.Pending, st.ReplacedAt = true, &p.At
		}
		return err
	})
	return st, err
}

func readPrevious(ctx context.Context, tx pgx.Tx) (*previousRow, error) {
	var raw []byte
	err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, previousSetting).Scan(&raw)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var p previousRow
	if err := json.Unmarshal(raw, &p); err != nil || p.Sealed == "" {
		return nil, fmt.Errorf("%s is malformed", previousSetting)
	}
	return &p, nil
}

func (r *Replacer) lock(ctx context.Context, tx pgx.Tx) error {
	_, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext($1))`, rekeyLock)
	return err
}

func (r *Replacer) event(by audit.Actor, action string, details map[string]any) audit.Event {
	return audit.Event{Actor: by, Action: action, Outcome: audit.Success, TargetType: "remote_keys", Details: details}
}

// Replace makes new keys and keeps the old ones as the previous. It is
// refused while an earlier replacement is not finished, so a retry never
// loses the keys a rollback needs. The configuration is then written and the
// running server follows; if writing fails the new keys stay saved and Apply
// finishes the job.
func (r *Replacer) Replace(ctx context.Context, by audit.Actor) error {
	fresh, err := newSecrets()
	if err != nil {
		return err
	}
	err = r.o.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := r.lock(ctx, tx); err != nil {
			return err
		}
		if p, err := readPrevious(ctx, tx); err != nil {
			return err
		} else if p != nil {
			return ErrRekeyPending
		}
		cur, err := loadCurrent(ctx, tx, r.o.Sealer)
		if err != nil {
			return err
		}
		prev, err := sealedRow(r.o.Sealer, previousAAD, cur, previousRow{At: r.o.Now().UTC()})
		if err != nil {
			return err
		}
		if err := putSetting(ctx, tx, previousSetting, prev); err != nil {
			return err
		}
		if err := storeSecrets(ctx, tx, r.o.Sealer, fresh); err != nil {
			return err
		}
		return r.o.Audit.Write(ctx, tx, r.event(by, "remote.keys_replace", map[string]any{"loginKey": "replaced", "sessionKey": "replaced"}))
	})
	if err != nil {
		return err
	}
	return r.use(fresh)
}

// Rollback puts the previous keys back, for a replacement MeshCentral did
// not accept.
func (r *Replacer) Rollback(ctx context.Context, by audit.Actor) error {
	var old *Secrets
	err := r.o.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := r.lock(ctx, tx); err != nil {
			return err
		}
		p, err := readPrevious(ctx, tx)
		if err != nil {
			return err
		}
		if p == nil {
			return ErrRekeyNone
		}
		old, err = openSecrets(r.o.Sealer, p.Sealed, previousAAD)
		if err != nil {
			return err
		}
		if err := storeSecrets(ctx, tx, r.o.Sealer, old); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, previousSetting); err != nil {
			return err
		}
		return r.o.Audit.Write(ctx, tx, r.event(by, "remote.keys_rollback", map[string]any{"replacedAt": p.At}))
	})
	if err != nil {
		return err
	}
	return r.use(old)
}

// Finish deletes the previous keys, once MeshCentral works with the new ones.
func (r *Replacer) Finish(ctx context.Context, by audit.Actor) error {
	if r.o.Connected == nil || !r.o.Connected() {
		return ErrRekeyNotWorking
	}
	return r.o.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := r.lock(ctx, tx); err != nil {
			return err
		}
		p, err := readPrevious(ctx, tx)
		if err != nil {
			return err
		}
		if p == nil {
			return ErrRekeyNone
		}
		if _, err := tx.Exec(ctx, `DELETE FROM settings WHERE key = $1`, previousSetting); err != nil {
			return err
		}
		return r.o.Audit.Write(ctx, tx, r.event(by, "remote.keys_finish", map[string]any{"replacedAt": p.At}))
	})
}

// Apply writes MeshCentral's configuration from the keys the database holds
// and gives the running server the login key. It is safe to repeat.
func (r *Replacer) Apply(ctx context.Context) error {
	var cur *Secrets
	err := r.o.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		cur, err = loadCurrent(ctx, tx, r.o.Sealer)
		return err
	})
	if err != nil {
		return err
	}
	return r.use(cur)
}

// Sync follows a replacement another server made: when the database holds
// other keys than this server uses, it applies them. Run it on a timer.
func (r *Replacer) Sync(ctx context.Context) error {
	var cur *Secrets
	err := r.o.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		cur, err = loadCurrent(ctx, tx, r.o.Sealer)
		return err
	})
	if err != nil {
		return err
	}
	r.mu.Lock()
	same := subtle.ConstantTimeCompare(cur.LoginKey, r.cur.LoginKey) == 1 && cur.SessionKey == r.cur.SessionKey
	r.mu.Unlock()
	if same {
		return nil
	}
	return r.use(cur)
}

// Run follows other servers' replacements every half minute.
func (r *Replacer) Run(ctx context.Context) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			_ = r.Sync(ctx)
		}
	}
}

// use writes the configuration for s and makes the running server sign with
// its login key. The file comes first: MeshCentral restarts on it, and the
// server's connection then reconnects with the new key.
func (r *Replacer) use(s *Secrets) error {
	if r.o.Write != nil {
		if err := r.o.Write(s); err != nil {
			slog.Error("remote access: writing the MeshCentral configuration after a key replacement failed", "error", err)
			return ErrRekeyNotApplied
		}
	}
	for _, u := range r.o.Users {
		u.SetLoginKey(s.LoginKey)
	}
	r.mu.Lock()
	r.cur = s
	r.mu.Unlock()
	return nil
}

func loadCurrent(ctx context.Context, tx pgx.Tx, sealer *secrets.Sealer) (*Secrets, error) {
	var raw []byte
	if err := tx.QueryRow(ctx, `SELECT value FROM settings WHERE key = $1`, secretsSetting).Scan(&raw); err != nil {
		return nil, err
	}
	var st sealedSecrets
	if err := json.Unmarshal(raw, &st); err != nil {
		return nil, err
	}
	return openSecrets(sealer, st.Sealed, secretsAAD)
}

func openSecrets(sealer *secrets.Sealer, sealed, aad string) (*Secrets, error) {
	plain, err := sealer.Open(sealed, []byte(aad))
	if err != nil {
		return nil, err
	}
	var p plainSecrets
	if err := json.Unmarshal(plain, &p); err != nil {
		return nil, err
	}
	key, err := decodeKey(p.LoginKey)
	if err != nil || len(p.SessionKey) < 32 {
		return nil, errors.New("remote access secrets are malformed")
	}
	return &Secrets{LoginKey: key, SessionKey: p.SessionKey}, nil
}

func decodeKey(h string) ([]byte, error) {
	k, err := hex.DecodeString(h)
	if err != nil || len(k) != meshcentral.KeySize {
		return nil, errors.New("bad key")
	}
	return k, nil
}

func sealedRow(sealer *secrets.Sealer, aad string, s *Secrets, p previousRow) ([]byte, error) {
	plain, err := json.Marshal(plainSecrets{LoginKey: meshcentral.KeyHex(s.LoginKey), SessionKey: s.SessionKey}) //nolint:gosec // the sealed record that carries the session key is the point
	if err != nil {
		return nil, err
	}
	p.Sealed, err = sealer.Seal(plain, []byte(aad))
	if err != nil {
		return nil, err
	}
	return json.Marshal(p)
}

func putSetting(ctx context.Context, tx pgx.Tx, key string, value []byte) error {
	_, err := tx.Exec(ctx, `INSERT INTO settings (key, value) VALUES ($1, $2)
		ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, updated_at = now()`, key, value)
	return err
}
