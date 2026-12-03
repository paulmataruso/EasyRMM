package logstore

import (
	"context"
	"errors"
	"fmt"
	"os"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// ErrFull is the store refusing logs because it is short of space (ADR-0060,
// Ingest stops before the disk fills): the whole store is past its size cap or
// its free-disk floor, or the organization holds more than its share while
// the store is past 90% of its usable space. Agents keep their spools and
// pause.
var ErrFull = errors.New("logstore: the log store is full")

// Space is a filesystem's size and free space in bytes.
type Space struct {
	Total, Free uint64
}

// Space limits (ADR-0060): the floor is 10 GiB or 5% of the filesystem,
// whichever is larger; past 90% of the usable space ingest is refused first
// to the organizations that hold more than their share.
const (
	FloorBytes      = 10 << 30
	FloorPercent    = 5
	ShareStartsAt   = 90
	ShareMultiplier = 2
	// BallastBytes is the size of the ballast file in the logs root.
	BallastBytes = 2 << 30
	// BallastName is the ballast's file name in the logs root.
	BallastName = "ballast"
)

// SpaceSource is where the store learns its room: the filesystem of its logs
// root (read through a read-only mount), the size the log store's database
// holds, what else shares the filesystem, and what the platform and each
// organization set.
type SpaceSource interface {
	// Space reads the logs root's filesystem.
	Space() (Space, error)
	// Reserve is what the floor also keeps for others sharing the filesystem
	// (the updater's copy and the main database's growth), or 0.
	Reserve(ctx context.Context) (int64, error)
	// MaxSize is the platform's size cap for the store, or 0 for none.
	MaxSize(ctx context.Context) (int64, error)
	// Share is the fraction of the usable space an organization may hold when
	// the store is past ShareStartsAt percent of it.
	Share(ctx context.Context, org uuid.UUID) (float64, error)
	// Ballast says whether the ballast file is in the logs root (seen through
	// the read-only mount); known is false where the logs root is not read.
	Ballast() (present, known bool)
}

// SpaceState is what the store knows of its room, for the console.
type SpaceState struct {
	// Measured is false where the logs root is not visible to the server: no
	// limit is then enforced but the cap's.
	Measured   bool   `json:"measured"`
	TotalBytes int64  `json:"totalBytes"`
	FreeBytes  int64  `json:"freeBytes"`
	FloorBytes int64  `json:"floorBytes"`
	StoreBytes int64  `json:"storeBytes"`
	MaxBytes   int64  `json:"maxBytes"`
	Stopped    bool   `json:"stopped"`
	Reason     string `json:"reason,omitempty"`
	// Ballast is the ballast file's state: "present", "missing" or "unknown".
	Ballast string `json:"ballast"`
	// SharePastStart says the store is past the point where organizations
	// over their share are refused.
	SharePastStart bool `json:"sharePastStart"`
}

// spaceCache keeps what is costly to read: the store's size and each
// organization's use, for a minute.
type spaceCache struct {
	mu    sync.Mutex
	at    time.Time
	store int64
	orgs  map[uuid.UUID]int64
}

// SetSpace has ingest respect the store's room. Without it ingest is bounded
// by the quotas alone.
func (s *Store) SetSpace(src SpaceSource) { s.space = src }

const spaceTTL = time.Minute

// sizes reads the store's size and each organization's, at most once a minute.
func (s *Store) sizes(ctx context.Context) (int64, map[uuid.UUID]int64, error) {
	c := &s.spaceCache
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.orgs != nil && s.now().Sub(c.at) < spaceTTL {
		return c.store, c.orgs, nil
	}
	var total int64
	orgs := map[uuid.UUID]int64{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT pg_database_size(current_database())`).Scan(&total); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT organization_id, coalesce(sum(octet_length(compressed_data)), 0)::bigint FROM log_blocks GROUP BY organization_id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var o uuid.UUID
			var n int64
			if err := rows.Scan(&o, &n); err != nil {
				return err
			}
			orgs[o] = n
		}
		return rows.Err()
	})
	if err != nil {
		return 0, nil, err
	}
	c.at, c.store, c.orgs = s.now(), total, orgs
	return total, orgs, nil
}

// floor is the free space ingest keeps: 10 GiB or 5% of the filesystem, the
// larger, and what others sharing it need.
func floor(sp Space, reserve int64) int64 {
	f := int64(sp.Total / 100 * FloorPercent) //nolint:gosec // a size in bytes, below 2^63
	if f < FloorBytes {
		f = FloorBytes
	}
	return f + reserve
}

// State measures the store's room now.
func (s *Store) State(ctx context.Context) SpaceState {
	st := SpaceState{Ballast: "unknown"}
	if s.space == nil {
		return st
	}
	if present, known := s.space.Ballast(); known {
		st.Ballast = "missing"
		if present {
			st.Ballast = "present"
		}
	}
	st.MaxBytes, _ = s.space.MaxSize(ctx)
	size, _, err := s.sizes(ctx)
	if err == nil {
		st.StoreBytes = size
	}
	if st.MaxBytes > 0 && err == nil && size >= st.MaxBytes {
		st.Stopped, st.Reason = true, "the store has reached its size cap"
	}
	sp, err := s.space.Space()
	if err != nil {
		return st
	}
	reserve, _ := s.space.Reserve(ctx)
	st.Measured = true
	st.TotalBytes, st.FreeBytes, st.FloorBytes = int64(sp.Total), int64(sp.Free), floor(sp, reserve) //nolint:gosec // a size in bytes, below 2^63
	if !st.Stopped && st.FreeBytes < st.FloorBytes {
		st.Stopped, st.Reason = true, "the free space on the logs disk is below its floor"
	}
	if usable := st.TotalBytes - st.FloorBytes; usable > 0 && st.StoreBytes*100 > usable*ShareStartsAt {
		st.SharePastStart = true
	}
	return st
}

// Stopped says why ingest is stopped for everyone, or "": the cap, or the
// free-disk floor.
func (s *Store) Stopped(ctx context.Context) string {
	if s.space == nil {
		return ""
	}
	if st := s.State(ctx); st.Stopped {
		return st.Reason
	}
	return ""
}

// admit decides whether a batch from an organization is taken: not when the
// store is stopped, and not from an organization over its share once the store
// is past 90% of its usable space. A source of room that fails never refuses
// logs: the problem is logged and the quotas still bound the intake.
func (s *Store) admit(ctx context.Context, org uuid.UUID) error {
	if s.space == nil {
		return nil
	}
	st := s.State(ctx)
	if st.Stopped {
		return fmt.Errorf("%w: %s", ErrFull, st.Reason)
	}
	if !st.SharePastStart {
		return nil
	}
	_, orgs, err := s.sizes(ctx)
	if err != nil {
		return nil //nolint:nilerr // a share that cannot be read is not enforced this time
	}
	share, err := s.space.Share(ctx, org)
	if err != nil {
		return nil //nolint:nilerr // a share that cannot be read is not enforced this time
	}
	if float64(orgs[org]) > share*float64(st.TotalBytes-st.FloorBytes) {
		return fmt.Errorf("%w: the organization holds more than its share of the store", ErrFull)
	}
	return nil
}

// DiskSpace reads a directory's filesystem and the ballast in it: the logs
// root as the server sees it through a read-only mount.
type DiskSpace struct {
	Dir string
	// Stat reads a filesystem; the operating system's by default.
	Stat func(dir string) (Space, error)
}

// Read returns the filesystem's size and free space.
func (d DiskSpace) Read() (Space, error) {
	stat := d.Stat
	if stat == nil {
		stat = statfs
	}
	return stat(d.Dir)
}

// Ballast says whether the ballast file is there and large enough to matter.
func (d DiskSpace) Ballast() (present, known bool) {
	fi, err := os.Stat(d.Dir)
	if err != nil || !fi.IsDir() {
		return false, false
	}
	b, err := os.Stat(d.Dir + string(os.PathSeparator) + BallastName)
	return err == nil && b.Size() >= BallastBytes/2, true
}
