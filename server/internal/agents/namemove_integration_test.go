//go:build integration

package agents

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The heartbeat records where an agent connected, whether it can follow a move
// and where its MeshAgent connects (ADR-0061). A heartbeat that reports no
// capabilities says nothing about the second.
func TestNoteOriginAndMeshHost(t *testing.T) {
	f := newFixture(t)
	d, _ := f.enroll(f.hq, "pc-1")
	capable := func() bool {
		t.Helper()
		return f.count(`SELECT count(*) FROM devices WHERE id = $1 AND agent_last_origin = 'https://rmm.example.com' AND agent_move_capable`, d.ID) == 1
	}
	if err := f.svc.NoteOrigin(f.ctx, d.ID, "https://rmm.example.com", []string{agentproto.CapMoveEasyRMM}); err != nil {
		t.Fatal(err)
	}
	if !capable() {
		t.Fatal("origin and capability were not recorded")
	}
	// A first heartbeat of a process carries no capabilities: the answer stays.
	if err := f.svc.NoteOrigin(f.ctx, d.ID, "https://rmm.example.com", nil); err != nil {
		t.Fatal(err)
	}
	if !capable() {
		t.Error("a heartbeat without capabilities cleared the capability")
	}
	if err := f.svc.NoteOrigin(f.ctx, d.ID, "https://rmm.example.com", []string{"job.pwsh"}); err != nil {
		t.Fatal(err)
	}
	if capable() {
		t.Error("a build that no longer reports the capability is still taken for capable")
	}
	if err := f.svc.NoteMeshHost(f.ctx, d.ID, "mesh.rmm.example.com:443"); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM devices WHERE id = $1 AND agent_mesh_host = 'mesh.rmm.example.com:443'`, d.ID) != 1 {
		t.Error("MeshAgent's host was not recorded")
	}
}
