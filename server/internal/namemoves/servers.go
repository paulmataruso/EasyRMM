package namemoves

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The record of each server's .env (ADR-0061, "Names in .env"; written by
// package serverenv): the page lists them so that servers whose .env names
// different pairs are seen, and offers to forget those that are gone.

// StaleAfter is how long a server may go unseen before its record is ignored
// and the page offers to forget it.
const StaleAfter = 30 * 24 * time.Hour

// ErrNotStale is returned by ForgetServer for a server seen lately.
var ErrNotStale = errors.New("namemoves: that server was seen in the last 30 days")

// ServerRecord is what one server's .env names.
type ServerRecord struct {
	ID      string `json:"id"`
	Console string `json:"console"`
	Mesh    string `json:"mesh,omitempty"`
	// SeenAt is when the server last wrote its record (each start, and hourly
	// while it runs).
	SeenAt time.Time `json:"seenAt"`
	// Stale: not seen for StaleAfter, so ignored.
	Stale bool `json:"stale"`
}

// Servers lists the records, the oldest seen last.
func (s *Service) Servers(ctx context.Context) ([]ServerRecord, error) {
	out := []ServerRecord{}
	err := s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT server_id, console_url, coalesce(mesh_url, ''), seen_at FROM server_env_pairs ORDER BY seen_at DESC, server_id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var r ServerRecord
			if err := rows.Scan(&r.ID, &r.Console, &r.Mesh, &r.SeenAt); err != nil {
				return err
			}
			r.Stale = s.now().Sub(r.SeenAt) >= StaleAfter
			out = append(out, r)
		}
		return rows.Err()
	})
	return out, err
}

// ForgetServer drops the record of a server not seen for StaleAfter (audited).
func (s *Service) ForgetServer(ctx context.Context, actor audit.Actor, id string) error {
	return s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var console string
		var seen time.Time
		if err := tx.QueryRow(ctx, `SELECT console_url, seen_at FROM server_env_pairs WHERE server_id = $1`, id).Scan(&console, &seen); err != nil {
			return err
		}
		if s.now().Sub(seen) < StaleAfter {
			return ErrNotStale
		}
		if _, err := tx.Exec(ctx, `DELETE FROM server_env_pairs WHERE server_id = $1`, id); err != nil {
			return err
		}
		if s.d.Audit == nil {
			return nil
		}
		return s.d.Audit.Write(ctx, tx, audit.Event{Actor: actor, Action: "names.server_forgotten", Outcome: audit.Success,
			TargetType: "server", TargetID: id, Details: map[string]any{"console": console, "seenAt": seen}})
	})
}
