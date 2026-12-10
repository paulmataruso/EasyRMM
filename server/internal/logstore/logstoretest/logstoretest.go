// Package logstoretest provisions a disposable log store database for
// integration tests, beside testdb's main database.
package logstoretest

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"net/url"
	"os"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Quiet is a logger that says nothing.
var Quiet = slog.New(slog.NewTextHandler(io.Discard, nil))

// New makes a log store database as the deployment does: its own roles, a
// database owned by easyrmm_logs_owner, the schema migrated as that owner
// (twice: running it again changes nothing), and a runtime pool that assumes
// easyrmm_logs_app. superDSN connects as the superuser, for set-up that must
// bypass the runtime role.
func New(t testing.TB) (db *database.DB, superDSN string) {
	t.Helper()
	base := os.Getenv(testdb.EnvVar)
	if base == "" {
		t.Fatalf("%s is not set", testdb.EnvVar)
	}
	ctx := context.Background()
	admin, err := pgx.Connect(ctx, base)
	if err != nil {
		t.Fatal(err)
	}
	defer admin.Close(ctx)
	for _, r := range []string{"easyrmm_logs_owner", "easyrmm_logs_app"} {
		if _, err := admin.Exec(ctx, fmt.Sprintf(`DO $$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '%s') THEN CREATE ROLE %s NOLOGIN; END IF; END $$`, r, r)); err != nil && !database.IsUniqueViolation(err) {
			t.Fatal(err)
		}
	}
	suffix := make([]byte, 6)
	_, _ = rand.Read(suffix)
	name := "easyrmm_logs_t_" + hex.EncodeToString(suffix)
	if _, err := admin.Exec(ctx, "CREATE DATABASE "+name+" OWNER easyrmm_logs_owner"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		c, err := pgx.Connect(context.Background(), base)
		if err == nil {
			_, _ = c.Exec(context.Background(), "DROP DATABASE IF EXISTS "+name+" WITH (FORCE)")
			_ = c.Close(context.Background())
		}
	})
	if _, err := admin.Exec(ctx, "GRANT CONNECT ON DATABASE "+name+" TO easyrmm_logs_app"); err != nil {
		t.Fatal(err)
	}
	u, err := url.Parse(base)
	if err != nil {
		t.Fatal(err)
	}
	u.Path = "/" + name
	superDSN = u.String()
	cfg, err := pgx.ParseConfig(superDSN)
	if err != nil {
		t.Fatal(err)
	}
	cfg.RuntimeParams["role"] = "easyrmm_logs_owner"
	for range 2 {
		if err := logstore.Migrate(ctx, cfg, Quiet); err != nil {
			t.Fatal(err)
		}
	}
	db, err = database.Open(ctx, superDSN, database.PoolOptions{MaxConns: 6, AfterConnectSQL: "SET ROLE easyrmm_logs_app", Version: "test"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	return db, superDSN
}
