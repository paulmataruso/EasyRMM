package app

import (
	"context"
	"encoding/json"
	"log/slog"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/office"
)

// OfficeFeedSetting is the settings key that turns the server's lookups of
// Microsoft's Office release feed off (ADR-0105 D5, the owner's "yes, with
// off switch"). A JSON false turns them off; anything else, or no row, is on.
const OfficeFeedSetting = "office.feed_enabled"

// newOfficeFeed makes the Office release feed cache: dialed under the
// address policy, last good copy kept under the data directory, switched by
// OfficeFeedSetting (read at most every 30 seconds).
func newOfficeFeed(cfg *config.Config, db *database.DB, env *addrpolicy.Environment, log *slog.Logger) *office.Feed {
	dir := ""
	if cfg.DataDir != "" {
		dir = filepath.Join(cfg.DataDir, "office")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			log.Warn("office release feed: no directory for its copy; none is kept", "err", err)
			dir = ""
		}
	}
	return office.NewFeed(office.FeedConfig{
		Env:     env.Snapshot,
		Enabled: settingEnabled(db, OfficeFeedSetting, log),
		Dir:     dir,
		Log:     log,
	})
}

// settingEnabled reads a boolean platform setting that defaults to true, from
// a short cache.
func settingEnabled(db *database.DB, key string, log *slog.Logger) func() bool {
	var mu sync.Mutex
	var at time.Time
	on := true
	return func() bool {
		mu.Lock()
		defer mu.Unlock()
		if !at.IsZero() && time.Since(at) < 30*time.Second {
			return on
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			// One row always: a missing setting reads as true (on).
			var raw []byte
			if err := tx.QueryRow(ctx, `SELECT COALESCE((SELECT value FROM settings WHERE key = $1), 'true'::jsonb)`, key).Scan(&raw); err != nil {
				return err
			}
			v := true // anything that is not a JSON false is on
			if json.Unmarshal(raw, &v) != nil {
				v = true
			}
			on = v
			return nil
		})
		if err != nil {
			log.Warn("setting could not be read; keeping the last answer", "key", key, "err", err)
		}
		at = time.Now()
		return on
	}
}
