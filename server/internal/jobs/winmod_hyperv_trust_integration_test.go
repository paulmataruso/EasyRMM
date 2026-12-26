//go:build integration

package jobs

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Hyper-V host trust (ADR-0115 section 2.3) through the real winmod path, the real trust actions and a real PostgreSQL. A (HQ) is
// trusted on B (Branch).

const peerSID = "S-1-5-21-1-2-3-1001"

func (p *pairFixture) trustRead(ago, sid string) {
	p.t.Helper()
	p.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.host_trust_status'`, p.a)
	p.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.host_trust_status', '', now() - $2::interval, false, $3)`,
		p.a, ago, fmt.Sprintf(`{"domainMember":true,"domain":"contoso.test","computerName":"HV-A","computerSid":%q}`, sid))
}

func (p *pairFixture) trust(who access.Caller, action string, grant uuid.UUID, extra, confirm string) (*WinmodRun, error) {
	params := fmt.Sprintf(`{"device":"HV-B","peerDeviceId":%q,"grantId":%q%s}`, p.a, grant, extra)
	return p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: p.b, Action: action, Params: json.RawMessage(params), Confirm: confirm})
}

func TestHyperVHostTrustGrant(t *testing.T) {
	p := pairFixtureNew(t)
	grant := uuid.New()
	const action = "hyperv.host_trust_grant"
	ask := func(who access.Caller, confirm string) error {
		_, err := p.trust(who, action, grant, `,"hours":8`, confirm)
		return err
	}
	code := func(err error) string {
		t.Helper()
		e, ok := apperr.As(err)
		if !ok {
			t.Fatalf("not refused: %v", err)
		}
		return e.Code
	}
	p.trustRead("1 minute", peerSID)
	// Only an organization administrator: a Site Administrator has no hyperv.trust, a technician neither.
	for _, who := range []access.Caller{p.siteAdmin, p.tech} {
		// The framework refuses a device the caller may not use the action on, naming the field.
		err := ask(who, action+":HV-B")
		if e, ok := apperr.As(err); !ok || e.Fields["deviceIds"] == "" {
			t.Errorf("%s was not refused: %v", who.Actor.Label, err)
		}
	}
	// The computer's name is typed, and the step-up asked.
	if err := ask(p.admin, ""); err == nil {
		t.Error("accepted with no typed confirmation")
	}
	p.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	if err := ask(p.admin, action+":HV-B"); err == nil {
		t.Error("accepted with no step-up")
	}
	p.svc.SetStepUp(stepUpStub{})
	// A peer that did not report itself lately, or could not name its account, is refused.
	p.trustRead("20 minutes", peerSID)
	if c := code(ask(p.admin, action+":HV-B")); c != "trust_peer_unread" {
		t.Errorf("an old read: %s", c)
	}
	p.trustRead("1 minute", "")
	if c := code(ask(p.admin, action+":HV-B")); c != "trust_peer_unread" {
		t.Errorf("no account: %s", c)
	}
	// A client cannot name the account itself.
	if _, err := p.trust(p.admin, action, grant, `,"_peer":{"sid":"S-1-5-21-9","name":"X","domain":"contoso.test"}`, action+":HV-B"); err == nil {
		t.Error("a request with its own _peer was accepted")
	}
	if n := p.jobsOf(p.b, action); n != 0 {
		t.Fatalf("%d jobs after refusals only", n)
	}

	p.trustRead("1 minute", peerSID)
	if err := ask(p.admin, action+":HV-B"); err != nil {
		t.Fatal(err)
	}
	signed := p.str(`SELECT j.params::text FROM jobs j JOIN job_runs r ON r.job_id = j.id WHERE r.device_id = $1 AND j.winmod->>'action' = $2`, p.b, action)
	for _, want := range []string{peerSID, "HV-A", "contoso.test"} {
		if !strings.Contains(signed, want) {
			t.Errorf("the signed parameters lack %q: %s", want, signed)
		}
	}
	// Audited on both hosts, with the account and the window.
	for _, dev := range []uuid.UUID{p.a, p.b} {
		n := p.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.trust_grant_requested' AND target_id = $1 AND device_id = $2 AND details->>'peerSid' = $3 AND details->>'hours' = '8'`,
			grant.String(), dev, peerSID)
		if n != 1 {
			t.Errorf("%d audit rows on %s", n, dev)
		}
	}
}

func TestHyperVHostTrustRevokeAndExpiry(t *testing.T) {
	p := pairFixtureNew(t)
	grant := uuid.New()
	const revoke = "hyperv.host_trust_revoke"
	// A move between the two is open: its trust is not ended.
	recv, send := uuid.New(), uuid.New()
	p.waiting(recv, send)
	_, err := p.trust(p.admin, revoke, grant, "", revoke+":HV-B")
	if e, ok := apperr.As(err); !ok || e.Code != "trust_in_use" {
		t.Fatalf("revoke during a move: %v", err)
	}
	p.exec(`UPDATE hyperv_operations SET state = 'failed', settled_at = now(), hold = false`)
	if _, err := p.trust(p.admin, revoke, grant, "", revoke+":HV-B"); err != nil {
		t.Fatal(err)
	}
	for _, dev := range []uuid.UUID{p.a, p.b} {
		if n := p.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.trust_revoke_requested' AND target_id = $1 AND device_id = $2`, grant.String(), dev); n != 1 {
			t.Errorf("%d revoke rows on %s", n, dev)
		}
	}

	// The host's task ended a trust: the next read records it once, on both hosts.
	ended := fmt.Sprintf(`{"domainMember":true,"ended":[{"grantId":%q,"peerDeviceId":%q,"peerName":"HV-A","peerSid":%q,"endedAt":"2026-12-26T10:00:00Z","how":"expired","removed":true},`+
		`{"grantId":%q,"peerDeviceId":%q,"peerName":"HV-A","peerSid":%q,"endedAt":"2026-12-26T10:00:00Z","how":"revoked","removed":true}]}`,
		grant, p.a, peerSID, uuid.New(), p.a, peerSID)
	for range 2 {
		run, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.b, Action: "hyperv.host_trust_status", Params: json.RawMessage(`{}`)})
		if err != nil {
			t.Fatal(err)
		}
		p.complete(p.b, run.RunID, hvLine(true, ended, ""))
	}
	for _, dev := range []uuid.UUID{p.a, p.b} {
		if n := p.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.trust_expired' AND device_id = $1`, dev); n != 1 {
			t.Errorf("%d expiry rows on %s", n, dev)
		}
	}
}
