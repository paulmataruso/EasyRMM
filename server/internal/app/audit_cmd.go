package app

import (
	"context"
	"fmt"
	"io"
	"log/slog"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auditfwd"
	"github.com/paulmataruso/easyrmm/server/internal/config"
)

// checkRestored is the start-time check of ADR-0062, as the database's owner.
func checkRestored(ctx context.Context, migCfg *pgx.ConnConfig, log *slog.Logger) error {
	conn, err := pgx.ConnectConfig(ctx, migCfg)
	if err != nil {
		return err
	}
	defer conn.Close(context.WithoutCancel(ctx))
	_, err = audit.CheckStart(ctx, conn, log)
	return err
}

// AuditHead prints the audit log's head: `easyrmm-server audit head`.
func AuditHead(ctx context.Context, cfg *config.Config, out io.Writer) error {
	return withOwner(ctx, cfg, func(conn *pgx.Conn) error {
		h, err := audit.HeadCommand(ctx, conn)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(out, h.String())
		return err
	})
}

// AuditRestored records a restore: `easyrmm-server audit restored`.
func AuditRestored(ctx context.Context, cfg *config.Config, o audit.RestoredOptions, out io.Writer) error {
	return withOwner(ctx, cfg, func(conn *pgx.Conn) error {
		id, err := audit.Restored(ctx, conn, o)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintf(out, "Recorded the restore as audit record %d.\n", id)
		return err
	})
}

// AuditStopForwarding turns forwarding off with nothing left to deliver:
// `easyrmm-server audit stop-forwarding`.
func AuditStopForwarding(ctx context.Context, cfg *config.Config, out io.Writer) error {
	return withOwner(ctx, cfg, func(conn *pgx.Conn) error {
		changed, err := auditfwd.StopForwarding(ctx, conn)
		if err != nil {
			return err
		}
		if !changed {
			_, err = fmt.Fprintln(out, "Audit forwarding is not set up. Nothing to stop.")
			return err
		}
		_, err = fmt.Fprintln(out, "Audit forwarding is off. Turn it on again in Settings, Audit forwarding.")
		return err
	})
}

func withOwner(ctx context.Context, cfg *config.Config, fn func(*pgx.Conn) error) error {
	migCfg, err := pgx.ParseConfig(cfg.DatabaseMigrationURL)
	if err != nil {
		return fmt.Errorf("EASYRMM_DATABASE_MIGRATION_URL: %w", err)
	}
	conn, err := pgx.ConnectConfig(ctx, migCfg)
	if err != nil {
		return err
	}
	defer conn.Close(context.WithoutCancel(ctx))
	return fn(conn)
}
