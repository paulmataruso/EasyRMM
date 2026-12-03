//go:build integration

package quickassist_test

import (
	"context"
	"strings"
	"sync"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/meshcentral"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/remote"
)

// fakeMesh is the part of MeshCentral the remote service reads here: its list
// of nodes. Any other call panics, so a test that reaches one fails.
type fakeMesh struct {
	remote.Mesh
	mu    sync.Mutex
	nodes []meshcentral.Node
}

func (m *fakeMesh) set(n ...meshcentral.Node) { m.mu.Lock(); m.nodes = n; m.mu.Unlock() }
func (m *fakeMesh) Nodes(context.Context) ([]meshcentral.Node, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]meshcentral.Node(nil), m.nodes...), nil
}
func (m *fakeMesh) Connected() bool { return true }

// meshFx is an active session with a remote service reading a fake MeshCentral.
type meshFx struct {
	*fx
	mesh *fakeMesh
	rem  *remote.Service
	dev  uuid.UUID
	sid  uuid.UUID
	hex  string
	key  string
}

func newMeshFx(t *testing.T) *meshFx {
	f := newFx(t)
	m := &meshFx{fx: f, mesh: &fakeMesh{}}
	m.dev, m.sid = f.activeSession(true)
	m.hex = strings.Repeat("ab", 48)
	var err error
	if m.key, err = agentproto.MeshNodeKey(m.hex); err != nil {
		t.Fatal(err)
	}
	site := f.id(`SELECT site_id FROM devices WHERE id = $1`, m.dev)
	f.exec(`INSERT INTO mesh_sites (site_id, organization_id, mesh_id, synced_name) VALUES ($1, $2, 'mesh//quickassist-test', 'QA')`, site, f.acme)
	m.rem = remote.New(f.db, audit.New(f.db, nil), m.mesh, remote.Config{}, nil)
	f.svc.SetNodeTags(func(_ context.Context, key string) (string, bool, error) {
		m.mesh.mu.Lock()
		defer m.mesh.mu.Unlock()
		for _, n := range m.mesh.nodes {
			if n.ID == key {
				return n.Agent.Tag, true, nil
			}
		}
		return "", false, nil
	})
	m.rem.OnQuickAssistMesh(f.svc.NotifyMesh)
	return m
}

func (m *meshFx) node(tag string, conn int) meshcentral.Node {
	return meshcentral.Node{ID: m.key, MeshID: "mesh//quickassist-test", Conn: conn, Agent: meshcentral.AgentInfo{Type: 4, Tag: tag}}
}

func (m *meshFx) sync() {
	m.t.Helper()
	if err := m.rem.SyncDevices(m.ctx); err != nil {
		m.t.Fatal(err)
	}
}

func (m *meshFx) linked() bool {
	m.t.Helper()
	return m.count(`SELECT count(*) FROM devices WHERE id = $1 AND mesh_node_id = $2`, m.dev, m.key) == 1
}

func (m *meshFx) session() *quickassist.Session {
	m.t.Helper()
	tech := m.user(rbac.RoleTechnician, m.acme)
	list, err := m.svc.ListSessions(m.ctx, tech, m.acme, []string{quickassist.SessionActive})
	if err != nil || len(list) != 1 {
		m.t.Fatalf("list: %v %v", list, err)
	}
	return list[0]
}

// A node MeshCentral already knows with another session's Tag is refused when
// the runner names it, and the refusal is audited; its own Tag passes.
func TestNodeWithAnotherTagIsRefusedAtOnce(t *testing.T) {
	m := newMeshFx(t)
	m.mesh.set(m.node(quickassist.SessionTag(uuid.New()), 1))
	err := m.svc.SetMeshNode(m.ctx, m.dev, m.hex, quickassist.MeshSteps{})
	if ae, ok := apperr.As(err); !ok || ae.Code != "node_mismatch" {
		t.Fatalf("a foreign node: %v", err)
	}
	if m.linked() {
		t.Fatal("the refused node is linked")
	}
	if got := m.actions("quickassist.session.node_refused"); len(got) != 1 || got[0] != "quickassist.session.node_refused:denied" {
		t.Fatalf("audit: %v", got)
	}
	m.mesh.set(m.node("", 1))
	if err := m.svc.SetMeshNode(m.ctx, m.dev, m.hex, quickassist.MeshSteps{}); err == nil {
		t.Fatal("a node without a Tag was accepted")
	}
	m.mesh.set(m.node(strings.ToUpper(quickassist.SessionTag(m.sid)), 1))
	if err := m.svc.SetMeshNode(m.ctx, m.dev, m.hex, quickassist.MeshSteps{}); err != nil {
		t.Fatalf("the session's own node: %v", err)
	}
	if !m.linked() {
		t.Fatal("the node is not linked")
	}
}

// A node MeshCentral did not know yet is accepted, and the sync refuses it
// once it shows up with a Tag that is not the session's.
func TestNodeThatAppearsLaterWithAnotherTagIsUnlinked(t *testing.T) {
	m := newMeshFx(t)
	if err := m.svc.SetMeshNode(m.ctx, m.dev, m.hex, quickassist.MeshSteps{}); err != nil {
		t.Fatal(err)
	}
	m.mesh.set(m.node(quickassist.SessionTag(uuid.New()), 1))
	m.sync()
	if m.linked() {
		t.Fatal("the foreign node stays linked")
	}
	if got := m.actions("quickassist.session.node_refused"); len(got) != 1 {
		t.Fatalf("audit: %v", got)
	}
	if m.session().Steps[quickassist.StepNodeOnline].IsZero() == false {
		t.Fatal("a refused node made the session look online")
	}
}

// The session's own node stays linked, and each time its MeshAgent connects or
// disconnects the console's stream hears of it and the row says so.
func TestMeshAgentDisconnectIsPushedAndShownOnTheRow(t *testing.T) {
	m := newMeshFx(t)
	tech := m.user(rbac.RoleTechnician, m.acme)
	events, cancel, err := m.svc.Watch(m.ctx, tech, m.acme)
	if err != nil {
		t.Fatal(err)
	}
	defer cancel()
	if err := m.svc.SetMeshNode(m.ctx, m.dev, m.hex, quickassist.MeshSteps{}); err != nil {
		t.Fatal(err)
	}
	tag := quickassist.SessionTag(m.sid)

	m.mesh.set(m.node(tag, 1))
	m.sync()
	waitEvent(t, events, m.sid, quickassist.SessionMesh)
	s := m.session()
	if !m.linked() || s.MeshDisconnected || s.Steps[quickassist.StepNodeOnline].IsZero() {
		t.Fatalf("connected: linked %v, %+v", m.linked(), s)
	}

	m.mesh.set(m.node(tag, 0))
	m.sync()
	waitEvent(t, events, m.sid, quickassist.SessionMesh)
	if !m.session().MeshDisconnected {
		t.Fatal("the row does not say the MeshAgent disconnected")
	}

	// A sync that changes nothing sends nothing.
	m.sync()
	select {
	case ev := <-events:
		t.Fatalf("an event without a change: %+v", ev)
	default:
	}

	m.mesh.set(m.node(tag, 1))
	m.sync()
	waitEvent(t, events, m.sid, quickassist.SessionMesh)
	if m.session().MeshDisconnected {
		t.Fatal("the row still says disconnected")
	}
}

// A session whose MeshAgent never connected is not shown as disconnected.
func TestNeverConnectedMeshAgentIsNotDisconnected(t *testing.T) {
	m := newMeshFx(t)
	if err := m.svc.SetMeshNode(m.ctx, m.dev, m.hex, quickassist.MeshSteps{}); err != nil {
		t.Fatal(err)
	}
	m.mesh.set(m.node(quickassist.SessionTag(m.sid), 0))
	m.sync()
	if m.session().MeshDisconnected {
		t.Fatal("a MeshAgent that never connected is shown as lost")
	}
}
