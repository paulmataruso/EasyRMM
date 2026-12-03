package app

import (
	"context"
	"os"
	"syscall"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logsettings"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// logSpace is where the log store learns its room (logstore.SpaceSource): the
// logs root's filesystem through the read-only mount, what the platform and the
// organizations set, and, when the filesystem is shared with the server's data
// root, what the main database and the updater's copy need of it.
type logSpace struct {
	settings *logsettings.Service
	disk     logstore.DiskSpace
	db       *database.DB
	dataDir  string
	shared   func(a, b string) bool
}

func newLogSpace(settings *logsettings.Service, db *database.DB, logsRoot, dataDir string) *logSpace {
	return &logSpace{settings: settings, disk: logstore.DiskSpace{Dir: logsRoot}, db: db, dataDir: dataDir, shared: sameFilesystem}
}

func (l *logSpace) Space() (logstore.Space, error) { return l.disk.Read() }

func (l *logSpace) Ballast() (present, known bool) { return l.disk.Ballast() }

func (l *logSpace) MaxSize(ctx context.Context) (int64, error) { return l.settings.MaxSize(ctx) }

func (l *logSpace) Share(ctx context.Context, org uuid.UUID) (float64, error) {
	return l.settings.Share(ctx, org)
}

// Reserve is, on a filesystem the logs root shares with the server's data, room
// for the main database's growth and the updater's copy of it: twice the main
// database's size (the updater's own estimate of the data root is not read
// here).
func (l *logSpace) Reserve(ctx context.Context) (int64, error) {
	if l.dataDir == "" || !l.shared(l.disk.Dir, l.dataDir) {
		return 0, nil
	}
	var size int64
	err := l.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT pg_database_size(current_database())`).Scan(&size)
	})
	return 2 * size, err
}

// sameFilesystem says whether two directories are on one filesystem: their
// device numbers are equal.
func sameFilesystem(a, b string) bool {
	var x, y syscall.Stat_t
	if syscall.Stat(a, &x) != nil || syscall.Stat(b, &y) != nil {
		return false
	}
	return x.Dev == y.Dev
}

// logsRootVisible says whether the logs root is a directory the server can read.
func logsRootVisible(path string) bool {
	fi, err := os.Stat(path)
	return path != "" && err == nil && fi.IsDir()
}
