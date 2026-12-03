package agents

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net"
	"net/url"
	"slices"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Telling agents about a new name (ADR-0061, slices 3 and 4).

// SetMeshServer names MeshCentral's agent address in every heartbeat answer
// to a device with remote access, so that MeshAgents follow a change of it.
// meshURL is MeshCentral's public URL; nil names nothing.
func (s *Service) SetMeshServer(meshURL *url.URL) {
	if meshURL == nil || meshURL.Hostname() == "" {
		s.meshServer.Store(nil)
		return
	}
	port := meshURL.Port()
	if port == "" {
		port = "443"
	}
	// What MeshCentral writes in every settings file it serves.
	addr := "wss://" + net.JoinHostPort(meshURL.Hostname(), port) + "/agent.ashx"
	s.meshServer.Store(&addr)
}

// MoveInstruction signs the instruction that moves the device's agent from
// the address it reached the server on to the address to, bound to the nonce
// of the heartbeat request it answers, with the job key the device trusts
// (ADR-0057), and recorded as issued in the transaction that signs. Its ID
// is the same for the same move of the same device, so that an agent that
// failed it waits an hour before trying it again.
func (s *Service) MoveInstruction(ctx context.Context, device uuid.UUID, agent, nonce, from, to string, issuedAt time.Time) (*agentproto.SignedMove, error) {
	if s.keys == nil {
		return nil, ErrNoKey
	}
	sum := sha256.Sum256([]byte(agent + "\n" + from + "\n" + to))
	id := strconv.FormatInt(issuedAt.UnixMilli(), 36) + "-" + hex.EncodeToString(sum[:6])
	var out agentproto.SignedMove
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		key, _, err := s.keys.Issue(ctx, tx, device, agentproto.InstructionMove, id)
		if err != nil {
			return err
		}
		out, err = agentproto.SignMove(key, agentproto.MovePayload{
			V: agentproto.MovePayloadVersion, ID: id, DeviceID: device.String(), Agent: agent,
			From: from, To: to, Nonce: nonce, IssuedAt: issuedAt,
		})
		return err
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// NoteOrigin records the address a device's agent reached the server on, and
// whether the agent can follow a move, only when they differ from what is
// recorded, so the console can show how far a move has come and step 1 can
// wait for agents that cannot follow (ADR-0061). A heartbeat that reports no
// capabilities (a process's first one carries only the level-1 fields) says
// nothing about the second.
func (s *Service) NoteOrigin(ctx context.Context, device uuid.UUID, origin string, caps []string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if len(caps) == 0 {
			_, err := tx.Exec(ctx, `UPDATE devices SET agent_last_origin = $2 WHERE id = $1 AND agent_last_origin IS DISTINCT FROM $2`, device, origin)
			return err
		}
		canMove := slices.Contains(caps, agentproto.CapMoveEasyRMM)
		_, err := tx.Exec(ctx, `UPDATE devices SET agent_last_origin = $2, agent_move_capable = $3
			WHERE id = $1 AND (agent_last_origin IS DISTINCT FROM $2 OR agent_move_capable IS DISTINCT FROM $3)`, device, origin, canMove)
		return err
	})
}

// NoteMeshHost records the MeshCentral host the device's MeshAgent says its
// settings name, only when it changes, so that step 5 of a move can count the
// MeshAgents still on an old name (ADR-0061).
func (s *Service) NoteMeshHost(ctx context.Context, device uuid.UUID, host string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE devices SET agent_mesh_host = $2 WHERE id = $1 AND agent_mesh_host IS DISTINCT FROM $2`, device, host)
		return err
	})
}
