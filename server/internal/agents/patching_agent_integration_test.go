//go:build integration

package agents

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"net/netip"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A new device installs the EasyPatch agent too, however it enrolled, with
// the organization's automatic installs off (the default).
func TestEnrollmentQueuesThePatchingAgent(t *testing.T) {
	f := newFixture(t)
	f.svc.approvalWait = 20 * time.Millisecond
	queued := func(id uuid.UUID) int {
		return f.count(`SELECT count(*) FROM easypatch_installs WHERE device_id = $1 AND state = 'waiting' AND automatic AND attempts = 0`, id)
	}

	// The organization is not patched yet: nothing is queued.
	f.enroll(f.hq, "web-00")
	if f.count(`SELECT count(*) FROM easypatch_installs`) != 0 {
		t.Fatal("queued for an organization with no patching organization")
	}

	f.exec(`INSERT INTO easypatch_organizations (organization_id, easypatch_id, easypatch_name) VALUES ($1, gen_random_uuid(), 'Acme')`, f.org)
	if f.count(`SELECT count(*) FROM easypatch_organizations WHERE auto_install`) != 0 {
		t.Fatal("automatic installs are on")
	}

	// A site token, Linux.
	dev, _ := f.enroll(f.hq, "web-01")
	tok := dev.ID
	if queued(tok) != 1 {
		t.Fatalf("token enrollment: queued %d", queued(tok))
	}

	// Approval, Linux.
	secret := f.approvalToken("rollout", nil)
	pub, key, _ := ed25519.GenerateKey(rand.Reader)
	w := &waiter{f: f, token: secret, pub: pub, key: key, host: "web-02", ip: netip.MustParseAddr("198.51.100.21")}
	ask := func() {
		t.Helper()
		_, err := f.svc.Enroll(f.ctx, w.ip, agentproto.EnrollRequest{
			Token: secret, PublicKey: base64.StdEncoding.EncodeToString(pub),
			Facts: agentproto.Facts{Hostname: "web-02", OS: "Ubuntu 24.04", Platform: "linux", Arch: "amd64", AgentVersion: "1"},
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	ask()
	dec, err := f.svc.Approve(f.ctx, f.sys, ApproveInput{IDs: []uuid.UUID{f.requestID(w)}, SiteID: f.hq})
	if err != nil || len(dec.Devices) != 1 {
		t.Fatalf("approve: %+v %v", dec, err)
	}
	if queued(dec.Devices[0]) != 1 {
		t.Error("an approved device did not queue the EasyPatch agent")
	}

	// A Quick Assist computer and a processor with no package are left out.
	f.exec(`UPDATE devices SET quick_assist = true WHERE id = $1`, tok)
	f.exec(`DELETE FROM easypatch_installs`)
	f.svc.queuePatchingAgents(f.ctx, []uuid.UUID{tok})
	if f.count(`SELECT count(*) FROM easypatch_installs`) != 0 {
		t.Error("queued for a Quick Assist computer")
	}
	f.exec(`UPDATE devices SET quick_assist = false, agent_arch = '386' WHERE id = $1`, tok)
	f.svc.queuePatchingAgents(f.ctx, []uuid.UUID{tok})
	if f.count(`SELECT count(*) FROM easypatch_installs`) != 0 {
		t.Error("queued for a processor with no package")
	}
}
