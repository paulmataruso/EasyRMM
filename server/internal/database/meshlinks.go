package database

import (
	"context"
	"fmt"

	"github.com/jackc/pgx/v5"
)

// meshLinkLock is the advisory lock over which device holds which MeshCentral
// node ("MESHLINK").
const meshLinkLock = 0x4d4553484c494e4b

// LockMeshLinks serializes the transactions that change which device holds a
// MeshCentral node across more than one device row: the MeshCentral device
// sync and a heartbeat that relinks a node. It lasts until tx ends.
//
// Row locks cannot order the two. The sync locks the rows of every node, a
// relinking heartbeat its own row and the holder's, each in its own order.
// devices.mesh_node_id is unique, so changing it takes a FOR UPDATE row lock,
// which FOR KEY SHARE holders block, whatever the SELECT before it asked for.
// Take it first, before the transaction touches any device row.
func LockMeshLinks(ctx context.Context, tx pgx.Tx) error {
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, int64(meshLinkLock)); err != nil {
		return fmt.Errorf("database: locking MeshCentral links: %w", err)
	}
	return nil
}
