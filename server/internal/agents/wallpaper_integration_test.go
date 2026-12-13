//go:build integration

package agents

import (
	"bytes"
	"net/netip"
	"sync"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func (f *fixture) policyOf(d *Device) *agentproto.WallpaperPolicy {
	f.t.Helper()
	resp, err := f.svc.Heartbeat(f.ctx, d, netip.MustParseAddr("192.0.2.10"), agentproto.HeartbeatRequest{Facts: agentproto.Facts{
		Hostname: "pc", Platform: "windows", Arch: "amd64", AgentVersion: "1",
	}})
	if err != nil {
		f.t.Fatal(err)
	}
	return resp.Wallpaper
}

func TestSessionWallpaperPolicyFollowsTheGatewaysCountAndTheOrganizationSwitch(t *testing.T) {
	f := newFixture(t)
	dev, key := f.enroll(f.hq, "pc")
	node := nodeHex()
	nodeKey, _ := agentproto.MeshNodeKey(node)
	f.beat(dev, "pc", node)
	dev = f.auth(dev.ID.String(), key)
	if dev.MeshNodeID != nodeKey {
		t.Fatalf("node %q", dev.MeshNodeID)
	}

	var mu sync.Mutex
	open := map[string]int{}
	f.svc.SetDesktopSessions(func(n string) int { mu.Lock(); defer mu.Unlock(); return open[n] })
	set := func(n int) { mu.Lock(); open[nodeKey] = n; mu.Unlock() }

	if p := f.policyOf(dev); p != nil {
		t.Fatalf("a policy with no session: %+v", p)
	}

	// A technician opened a desktop session: the policy names them.
	user := f.uuid(`INSERT INTO users (email, display_name) VALUES ('tech@x.example', 'Ann Tech') RETURNING id`)
	sess := f.uuid(`INSERT INTO sessions (token_hash, user_id, state, idle_expires_at, expires_at)
		VALUES ($1, $2, 'active', now() + interval '1 hour', now() + interval '1 hour') RETURNING id`, bytes.Repeat([]byte{5}, 32), user)
	f.exec(`INSERT INTO remote_grants (launch_hash, cookie_hash, session_id, user_id, device_id, organization_id, site_id, kind, launch_expires_at, redeemed_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, 'desktop', now() + interval '1 minute', now())`,
		bytes.Repeat([]byte{6}, 32), bytes.Repeat([]byte{8}, 32), sess, user, dev.ID, f.org, f.hq)
	set(2)
	p := f.policyOf(dev)
	if p == nil || p.Sessions != 2 || p.Technician != "Ann Tech" || p.Organization != "Acme" || p.Site != "HQ" {
		t.Fatalf("policy %+v", p)
	}

	// The organization switched the feature off.
	f.exec(`UPDATE organizations SET session_wallpaper = false WHERE id = $1`, f.org)
	if p := f.policyOf(dev); p != nil {
		t.Fatalf("a policy where the organization said no: %+v", p)
	}
	f.exec(`UPDATE organizations SET session_wallpaper = true WHERE id = $1`, f.org)
	set(0)
	if p := f.policyOf(dev); p != nil {
		t.Fatalf("a policy after the last session closed: %+v", p)
	}

	// Without a count function (no remote access) there is never a policy.
	f.svc.SetDesktopSessions(nil)
	if p := f.policyOf(dev); p != nil {
		t.Fatalf("policy %+v", p)
	}
}

func TestADesktopChangeWakesTheDevicesAgent(t *testing.T) {
	f := newFixture(t)
	dev, _ := f.enroll(f.hq, "pc")
	node := nodeHex()
	nodeKey, _ := agentproto.MeshNodeKey(node)
	f.beat(dev, "pc", node)

	f.svc.DesktopChanged(f.ctx, nodeKey) // no wake function yet: nothing happens
	var got []uuid.UUID
	var reasons []string
	f.svc.OnWake(func(id uuid.UUID, reason string) { got = append(got, id); reasons = append(reasons, reason) })
	f.svc.DesktopChanged(f.ctx, "node//unknown")
	f.svc.DesktopChanged(f.ctx, "")
	if len(got) != 0 {
		t.Fatalf("woke %v for a device that is not ours", got)
	}
	f.svc.DesktopChanged(f.ctx, nodeKey)
	if len(got) != 1 || got[0] != dev.ID || reasons[0] != "desktop" {
		t.Fatalf("woke %v %v", got, reasons)
	}
}

func TestSessionWallpaperPolicyCountsBrokeredRDPSessions(t *testing.T) {
	f := newFixture(t)
	dev, key := f.enroll(f.hq, "pc")
	f.beat(dev, "pc", nodeHex())
	dev = f.auth(dev.ID.String(), key)
	user := f.uuid(`INSERT INTO users (email, display_name) VALUES ('rdp@x.example', 'Rae Tech') RETURNING id`)
	var mu sync.Mutex
	n := 0
	f.svc.SetRDPSessions(func(id uuid.UUID) (int, uuid.UUID) {
		mu.Lock()
		defer mu.Unlock()
		if id != dev.ID {
			return 0, uuid.Nil
		}
		return n, user
	})
	if p := f.policyOf(dev); p != nil {
		t.Fatalf("a policy with no session: %+v", p)
	}
	mu.Lock()
	n = 1
	mu.Unlock()
	p := f.policyOf(dev)
	if p == nil || p.Sessions != 0 || p.RDPSessions != 1 || p.Technician != "Rae Tech" || p.Organization != "Acme" {
		t.Fatalf("policy %+v", p)
	}
	f.exec(`UPDATE organizations SET session_wallpaper = false WHERE id = $1`, f.org)
	if p := f.policyOf(dev); p != nil {
		t.Fatalf("a policy where the organization said no: %+v", p)
	}
}
