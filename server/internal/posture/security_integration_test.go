//go:build integration

package posture_test

import (
	"testing"

	"github.com/google/uuid"
)

// inventory stores an inventory document as the agent API keeps it.
func (f *fixture) inventory(dev uuid.UUID, doc string) {
	f.t.Helper()
	f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2::jsonb)
		ON CONFLICT (device_id) DO UPDATE SET data = $2::jsonb, received_at = now()`, dev, doc)
}

func TestSecurityControlsReadTheInventory(t *testing.T) {
	f := newFixture(t)
	d := f.device("lx", "linux")
	f.module(d, "ssh", "in_place", 0, `{}`)
	before := f.load(d, "linux")
	if _, ok := controlState(t, f.reasons(d, "linux"), "secure-boot"); ok {
		t.Fatal("a computer whose agent sends no facts has the firmware controls")
	}

	// Secure Boot off and an extra root account: two controls that do not meet.
	f.inventory(d, `{"system":{"virtualization":""},"security":{"secureBoot":"off","tpm":{"present":true,"version":"2.0"},"accountsRead":true,
		"privileged":[{"name":"toor","why":"uid0","enabled":true}]}}`)
	p := f.load(d, "linux")
	if p.Word != "does not meet" || p.Failing != 2 || *p.Percent >= *before.Percent {
		t.Fatalf("%+v (before %+v)", p, before)
	}
	r, ok := controlState(t, f.reasons(d, "linux"), "privileged-accounts")
	if !ok || r.State != "not_in_place" || r.Detail == "" {
		t.Errorf("privileged accounts: %+v", r)
	}
	if r, ok := controlState(t, f.reasons(d, "linux"), "secure-boot"); !ok || r.State != "not_in_place" {
		t.Errorf("secure boot: %+v", r)
	}

	// Fixed: the computer meets again.
	f.inventory(d, `{"system":{"virtualization":""},"security":{"secureBoot":"on","tpm":{"present":true,"version":"2.0"},"accountsRead":true}}`)
	if p := f.load(d, "linux"); p.Word != "meets" || p.Failing != 0 {
		t.Fatalf("after the fix: %+v", p)
	}

	// An organization may weigh a control as it chooses, or leave it out (slice P4), like any other.
	f.inventory(d, `{"system":{"virtualization":""},"security":{"secureBoot":"off","accountsRead":true}}`)
	f.exec(`INSERT INTO posture_policies (organization_id, control_id, weight) VALUES ($1, 'secure-boot', 0), ($1, 'tpm', 0)`, f.org)
	if p := f.load(d, "linux"); p.Word != "meets" {
		t.Errorf("a control set to 0 still counts: %+v", p)
	}
}
