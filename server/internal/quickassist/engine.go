package quickassist

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

// The engines a session can use (ADR-0095).
const (
	EngineMesh   = "meshagent"
	EngineDirect = "direct"
)

// ServerEngine is the server's half of one remote-control engine. MeshAgent is
// the default and the fallback; Direct is the runner's own engine.
type ServerEngine interface {
	ID() string
	// Available says whether the engine can serve a computer of this
	// platform in this organization, and when it cannot, why, in words the
	// technician reads.
	Available(ctx context.Context, org uuid.UUID, platform string) (bool, string)
	// Ended runs inside the transaction that ended the session: it removes
	// what the engine holds for it on the server (a MeshCentral node, an
	// open relay).
	Ended(ctx context.Context, tx pgx.Tx, session, device uuid.UUID)
}

// engines lists what this server has; the default is first.
func (s *Service) engines() []ServerEngine {
	return []ServerEngine{meshEngine{s}, directEngine{s}}
}

// engineByID is the engine with that id, or MeshAgent for one the server does
// not know.
func (s *Service) engineByID(id string) ServerEngine {
	for _, e := range s.engines() {
		if e.ID() == id {
			return e
		}
	}
	return meshEngine{s}
}

type meshEngine struct{ s *Service }

func (meshEngine) ID() string { return EngineMesh }

// Available: MeshAgent serves every platform the runner runs on; whether
// MeshCentral is reachable is the remote service's own answer.
func (meshEngine) Available(context.Context, uuid.UUID, string) (bool, string) { return true, "" }

func (e meshEngine) Ended(ctx context.Context, tx pgx.Tx, _, device uuid.UUID) {
	e.s.removeSessionNode(ctx, tx, device)
}

type directEngine struct{ s *Service }

func (directEngine) ID() string { return EngineDirect }

// Available: Direct is built for Windows. Other systems use MeshAgent, and
// the session says so.
func (directEngine) Available(_ context.Context, _ uuid.UUID, platform string) (bool, string) {
	if platform != "windows" {
		return false, "Direct is not built for this system yet"
	}
	return true, ""
}

func (e directEngine) Ended(_ context.Context, _ pgx.Tx, session, _ uuid.UUID) {
	e.s.relay.closeSession(session, "the session ended")
}

// sessionEnded tells the session's engine that the session ended.
func (s *Service) sessionEnded(ctx context.Context, tx pgx.Tx, session, device uuid.UUID) {
	var id string
	if err := tx.QueryRow(ctx, `SELECT engine FROM quick_assist_sessions WHERE id = $1`, session).Scan(&id); err != nil {
		id = EngineMesh
	}
	s.engineByID(id).Ended(ctx, tx, session, device)
}
