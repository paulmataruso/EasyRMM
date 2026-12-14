//go:build integration

package keystore_test

import (
	"errors"
	"net/netip"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ADR-0081, amended 2026-12-12: the fleet encryption report, its history, and
// the rotation a person asks for.

func (r *reader) reportDetail(protection, method, status string, protectors ...string) {
	r.t.Helper()
	v := agentproto.EscrowVolume{ID: r.vol, Mount: "C:", Status: status, Protection: protection, Method: method, Kinds: []string{"recovery_password", "tpm"}}
	for _, p := range protectors {
		v.Protectors = append(v.Protectors, agentproto.EscrowProtector{ID: p})
	}
	if _, err := r.svc.ReportVolumes(r.ctx, r.dev, agentproto.EscrowVolumesReport{Volumes: []agentproto.EscrowVolume{v}}); err != nil {
		r.t.Fatal(err)
	}
}

func TestFleetReportShowsStateEscrowAndProtectionAndTheHistoryFollowsChanges(t *testing.T) {
	r := readFx(t)
	admin, _ := r.person("admin@example.com", rbac.RoleOrgAdmin)
	r.reportDetail("on", "XTS-AES 256", "encrypted", r.prot)

	rep, err := r.svc.EncryptionReport(r.ctx, admin, keystore.FleetFilter{Org: r.acme})
	if err != nil || len(rep.Volumes) != 1 {
		t.Fatalf("report: %+v %v", rep, err)
	}
	v := rep.Volumes[0]
	if v.Escrow != "escrowed" || v.Method != "XTS-AES 256" || v.Protection != "on" || v.Status != "encrypted" || rep.Summary.Encrypted != 1 || rep.Summary.NotEscrowed != 0 {
		t.Fatalf("volume: %+v summary %+v", v, rep.Summary)
	}
	if len(v.Protectors) != 2 || v.Protectors[0] != "recovery_password" {
		t.Fatalf("protector kinds: %v", v.Protectors)
	}
	// Narrowed to a site or a group that has none: nothing.
	if rep, _ = r.svc.EncryptionReport(r.ctx, admin, keystore.FleetFilter{Site: uuid.New()}); len(rep.Volumes) != 0 {
		t.Fatalf("another site: %+v", rep.Volumes)
	}
	if rep, _ = r.svc.EncryptionReport(r.ctx, admin, keystore.FleetFilter{Group: uuid.New()}); len(rep.Volumes) != 0 {
		t.Fatalf("another group: %+v", rep.Volumes)
	}

	// Suspended: one history line says so. The same report again adds none.
	r.reportDetail("off", "XTS-AES 256", "encrypted", r.prot)
	r.reportDetail("off", "XTS-AES 256", "encrypted", r.prot)
	rep, _ = r.svc.EncryptionReport(r.ctx, admin, keystore.FleetFilter{Org: r.acme})
	if rep.Summary.Suspended != 1 {
		t.Fatalf("summary: %+v", rep.Summary)
	}
	h, err := r.svc.EncryptionHistory(r.ctx, admin, r.fx.dev, keystore.FleetFilter{}, 50)
	if err != nil {
		t.Fatal(err)
	}
	var events []string
	for _, e := range h {
		events = append(events, e.Event+":"+e.Detail)
	}
	got := strings.Join(events, "|")
	if len(h) != 2 || !strings.Contains(got, "changed:protection on to off") || !strings.Contains(got, "appeared:") {
		t.Fatalf("history: %s", got)
	}
	// A volume the agent stops reporting is a line too, and leaves the report.
	if _, err := r.svc.ReportVolumes(r.ctx, r.dev, agentproto.EscrowVolumesReport{Volumes: []agentproto.EscrowVolume{}}); err != nil {
		t.Fatal(err)
	}
	if h, _ = r.svc.EncryptionHistory(r.ctx, admin, r.fx.dev, keystore.FleetFilter{}, 50); len(h) != 3 || h[0].Event != keystore.EventRemoved {
		t.Fatalf("history after removal: %+v", h)
	}
}

// A fully decrypted volume has protection off and no protectors; it is not "suspended", which is encrypted with protection off
// (rc.41 proof: the summary said suspended 1 for it).
func TestFleetReportDoesNotCountADecryptedVolumeAsSuspended(t *testing.T) {
	r := readFx(t)
	admin, _ := r.person("admin@example.com", rbac.RoleOrgAdmin)
	r.reportDetail("off", "", "decrypted")
	rep, err := r.svc.EncryptionReport(r.ctx, admin, keystore.FleetFilter{Org: r.acme})
	if err != nil {
		t.Fatal(err)
	}
	if s := rep.Summary; s.Suspended != 0 || s.NotEncrypted != 1 || s.Encrypted != 0 || s.Volumes != 1 {
		t.Fatalf("a decrypted volume: %+v", s)
	}
}

func TestFleetReportSaysNotEscrowedAndHidesAnotherOrganization(t *testing.T) {
	r := readFx(t)
	// A second computer of another organization has a volume with no key.
	other := r.dv(r.device(r.globex, r.gh, "gx1", "windows"), r.globex, r.gh)
	if _, err := r.svc.ReportVolumes(r.ctx, other, agentproto.EscrowVolumesReport{Volumes: []agentproto.EscrowVolume{
		{ID: `\\?\Volume{9}\`, Mount: "D:", Status: "encrypted", Protectors: []agentproto.EscrowProtector{{ID: "{P9}"}}},
	}}); err != nil {
		t.Fatal(err)
	}
	admin, _ := r.person("admin@example.com", rbac.RoleOrgAdmin) // an administrator of acme only
	rep, err := r.svc.EncryptionReport(r.ctx, admin, keystore.FleetFilter{})
	if err != nil || len(rep.Volumes) != 1 || rep.Volumes[0].DeviceID != r.fx.dev {
		t.Fatalf("acme's administrator sees: %+v %v", rep, err)
	}
	// The whole fleet, for the platform's own caller: the other one has no key.
	sys, _ := r.person("root@example.com", rbac.RoleSuperAdmin)
	rep, err = r.svc.EncryptionReport(r.ctx, sys, keystore.FleetFilter{Org: r.globex})
	if err != nil || len(rep.Volumes) != 1 || rep.Volumes[0].Escrow != "not_escrowed" || rep.Summary.NotEscrowed != 1 {
		t.Fatalf("globex: %+v %v", rep, err)
	}
}

func TestARequestedRotationNeedsThePermissionAndAStepUpAndIsAudited(t *testing.T) {
	r := readFx(t)
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician)
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	adminID := actx.Value(ctxUser{}).(uuid.UUID)

	// A technician holds no BitLocker permission.
	if err := r.svc.RequestRotation(tctx, tech, r.fx.dev, r.vol); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician: %v", err)
	}
	// An administrator without a step-up.
	if err := r.svc.RequestRotation(actx, admin, r.fx.dev, r.vol); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("no step-up: %v", err)
	}
	if got := r.audits(keystore.ActionRotationRequested); got != "denied:no_permission,denied:step_up_required" {
		t.Fatalf("refusals audited: %s", got)
	}
	// A volume that is not reported is not found.
	r.step.set(adminID, true)
	if err := r.svc.RequestRotation(actx, admin, r.fx.dev, "no-such-volume"); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("no such volume: %v", err)
	}
	if err := r.svc.RequestRotation(actx, admin, r.fx.dev, r.vol); err != nil {
		t.Fatal(err)
	}
	if got := r.str(`SELECT rotation_due::text || ':' || (rotation_due_at < now() - interval '9 minutes')::text FROM recovery_key_escrows WHERE protector_id = $1`, r.prot); got != "true:true" {
		t.Fatalf("the record: %s", got)
	}
	if got := r.audits(keystore.ActionRotationRequested); !strings.HasSuffix(got, ",success:") {
		t.Fatalf("audit: %s", got)
	}
	// The agent is told at once (no ten minutes to wait), and a second request is refused.
	if a := r.report(r.dev, r.vol, r.prot); len(a.Need) != 1 || a.Need[0].Rotating != r.prot {
		t.Fatalf("the rotation was not asked of the agent: %+v", a)
	}
	if err := r.svc.RequestRotation(actx, admin, r.fx.dev, r.vol); err == nil || !strings.Contains(err.Error(), "already under way") {
		t.Fatalf("a second request: %v", err)
	}
	// It follows the rotation of a read: add, verify, remove, superseded, and a history line.
	newProt := "{CCCCCCCC-0000-0000-0000-000000000004}"
	r.later()
	key, pub := r.instruction(r.dev)
	r.report(r.dev, r.vol, r.prot, newProt)
	if _, err := r.svc.Upload(r.ctx, r.dev, netip.Addr{}, r.record(r.dev, key, pub, r.vol, newProt, password2)); err != nil {
		t.Fatal(err)
	}
	r.report(r.dev, r.vol, newProt)
	h, _ := r.svc.EncryptionHistory(r.ctx, admin, r.fx.dev, keystore.FleetFilter{}, 50)
	var rotated, requested bool
	for _, e := range h {
		rotated = rotated || e.Event == keystore.EventRotated
		requested = requested || e.Event == keystore.EventRotationRequested
	}
	if !rotated || !requested {
		t.Fatalf("history: %+v", h)
	}
	rep, _ := r.svc.EncryptionReport(r.ctx, admin, keystore.FleetFilter{})
	if len(rep.Volumes) != 1 || rep.Volumes[0].LastRotation == nil || rep.Volumes[0].RotationDue {
		t.Fatalf("the report after the rotation: %+v", rep.Volumes)
	}
}

func TestAReplacementTheAgentMadeSupersedesTheOldRecord(t *testing.T) {
	r := readFx(t)
	newProt := "{CCCCCCCC-0000-0000-0000-000000000005}"
	r.later()
	key, pub := r.instruction(r.dev)
	r.report(r.dev, r.vol, r.prot, newProt)
	if _, err := r.svc.Upload(r.ctx, r.dev, netip.Addr{}, r.record(r.dev, key, pub, r.vol, newProt, password2)); err != nil {
		t.Fatal(err)
	}
	// Both are on the volume: both stay verified (the "add" mode).
	r.report(r.dev, r.vol, r.prot, newProt)
	if r.state(r.fx.dev, r.prot) != "verified" {
		t.Fatalf("the old record was retired while its protector is on the volume: %s", r.state(r.fx.dev, r.prot))
	}
	// The agent's replace removed the old protector: the old record is superseded.
	r.report(r.dev, r.vol, newProt)
	if r.state(r.fx.dev, r.prot) != "superseded" || r.state(r.fx.dev, newProt) != "verified" {
		t.Fatalf("records: %s, %s", r.state(r.fx.dev, r.prot), r.state(r.fx.dev, newProt))
	}
	if r.str(`SELECT count(*)::text FROM audit_log WHERE action = $1 AND details->>'replaced' = 'true'`, keystore.ActionRotated) != "1" {
		t.Fatal("the replacement is not audited")
	}
}
