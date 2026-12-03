//go:build integration

package grouppolicy_test

import (
	"crypto/rand"
	"encoding/json"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/secedit"
	. "github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy" //nolint:revive // the tests read as the package's own
)

func (f *fx) workstation(name string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	d := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at, roles, roles_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now(), now(), '[]'::jsonb, now()) RETURNING id`, f.org, f.site, name, key)
	f.poll(d)
	return d
}

func localRead(joined bool, inf string) string {
	b := secedit.Encode(inf, secedit.UTF16LE)
	data, _ := json.Marshal(map[string]any{"domainJoined": joined, "size": len(b), "sha256": hexSum(b), "tooLarge": false, "gz": gz64(b)})
	return `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":` + string(data) + `,"error":null}` + "\n"
}

const exportInf = "[Unicode]\r\nUnicode=yes\r\n[System Access]\r\nMinimumPasswordLength = 0\r\nPasswordComplexity = 0\r\n[Registry Values]\r\nMACHINE\\Software\\Microsoft\\Windows\\CurrentVersion\\Policies\\System\\EnableLUA=4,1\r\n[Version]\r\nsignature=\"$CHICAGO$\"\r\nRevision=1\r\n"

// The local policy editor through the server: a computer with no role at all is read and changed, the diff is made against its own export,
// the change is checked again as the job is made, and a computer joined to a domain is not changed.
func TestLocalSecurityPolicyEditor(t *testing.T) {
	f := newFx(t)
	pc := f.workstation("PC1")
	if _, err := f.svc.LocalSecurityModel(f.ctx, f.tech, pc); code(err) != "not_read" {
		t.Fatalf("a model before the read: %v", err)
	}
	run, err := f.jobs.RunWinmod(f.ctx, f.tech, jobsInput(pc, "local_secedit_read", `{}`))
	if err != nil {
		t.Fatalf("a Technician reading a computer's local policy: %v", err)
	}
	f.finish(pc, run, localRead(false, exportInf))
	m, err := f.svc.LocalSecurityModel(f.ctx, f.tech, pc)
	if err != nil || m.DomainJoined {
		t.Fatalf("model: %v %+v", err, m)
	}
	var length *SettingValue
	for i := range m.Settings {
		if m.Settings[i].ID == "MinimumPasswordLength" {
			length = &m.Settings[i]
		}
	}
	if length == nil || !length.Present || length.Value != 0 {
		t.Fatalf("the model does not hold the export's value: %+v", length)
	}
	if _, err := f.svc.LocalSecurityModel(f.ctx, f.ro, pc); err == nil {
		t.Error("Read-Only read a computer's local policy")
	}
	if _, err := f.svc.LocalSecurityModel(f.ctx, f.admin, f.otherDev); err == nil {
		t.Error("another organization's computer")
	}
	ops := []secedit.Op{{ID: "MinimumPasswordLength", Value: 12}, {ID: "PasswordComplexity", Value: 0}}
	if _, err := f.svc.PlanLocalSecurity(f.ctx, f.tech, pc, ops); err == nil {
		t.Error("a Technician planned a local change")
	}
	plan, err := f.svc.PlanLocalSecurity(f.ctx, f.admin, pc, ops)
	if err != nil {
		t.Fatal(err)
	}
	// Only the setting that differs is in the diff (the complexity is already 0).
	if len(plan.Diff) != 2 || plan.Diff[0].Op != "-" || plan.Diff[1].Text != "MinimumPasswordLength = 12" {
		t.Fatalf("diff: %+v", plan.Diff)
	}
	if _, err := f.svc.PlanLocalSecurity(f.ctx, f.admin, pc, []secedit.Op{{ID: "MinimumPasswordLength", Value: 0}}); err == nil {
		t.Error("a change that changes nothing")
	}
	apply := `{"inf":"` + plan.INF + `","infSha256":"` + plan.INFSHA256 + `",` + why + `}`
	if _, err := f.jobs.RunWinmod(f.ctx, f.tech, jobsInput(pc, "local_secedit_apply", apply)); err == nil {
		t.Error("a Technician changed a computer's local policy")
	}
	if _, err := f.jobs.RunWinmod(f.ctx, f.admin, jobsInput(pc, "local_secedit_apply", strings.Replace(apply, plan.INFSHA256, strings.Repeat("a", 64), 1))); err == nil {
		t.Error("a change with another hash than its content")
	}
	r, err := f.jobs.RunWinmod(f.ctx, f.admin, jobsInput(pc, "local_secedit_apply", apply))
	if err != nil {
		t.Fatalf("the change: %v", err)
	}
	f.finish(pc, r, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"Changed the local security policy of PC1.","before":{"file":"aaaaaaaaaaaa"},"after":{"file":"bbbbbbbbbbbb"},"verified":true,"notes":[]},"error":null}`+"\n")
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.group_policy.local_secedit_apply.change' AND details->>'verified' = 'true' AND details->>'set' LIKE '%MinimumPasswordLength = 12%' AND details->>'reason' = 'Tidy up the name'`); n != 1 {
		t.Errorf("the local change's audit row: %d", n)
	}

	// A registry policy change (IGroupPolicyObject): the plan is the same as for a GPO, the job is local_policy_apply.
	policy := `{"scope":"computer","ops":"[{\"op\":\"set\",\"key\":\"HKLM\\\\Software\\\\Policies\\\\Example\\\\Clock\",\"valueName\":\"Enabled\",\"type\":\"DWord\",\"value\":\"1\"}]","setting":"Enable the example clock",` + why + `}`
	if _, err := f.jobs.RunWinmod(f.ctx, f.tech, jobsInput(pc, "local_policy_apply", policy)); err == nil {
		t.Error("a Technician changed a computer's local registry policy")
	}
	if _, err := f.jobs.RunWinmod(f.ctx, f.admin, jobsInput(pc, "local_policy_apply", strings.Replace(policy, `HKLM`, `HKCU`, 1))); err == nil {
		t.Error("a user key under a computer scope")
	}
	rp, err := f.jobs.RunWinmod(f.ctx, f.admin, jobsInput(pc, "local_policy_apply", policy))
	if err != nil {
		t.Fatalf("the registry policy change: %v", err)
	}
	f.finish(pc, rp, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"Changed the policy setting Enable the example clock in the local policy of PC1.","before":{"HKLM\\Software\\Policies\\Example\\Clock\\Enabled":"not set"},"after":{"HKLM\\Software\\Policies\\Example\\Clock\\Enabled":"DWord: 1"},"verified":true,"notes":[]},"error":null}`+"\n")
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.group_policy.local_policy_apply.change' AND details->>'verified' = 'true' AND details->>'set' LIKE '%Example%' AND details->>'scope' = 'computer'`); n != 1 {
		t.Errorf("the local registry policy change's audit row: %d", n)
	}

	// A computer joined to a domain is not planned for.
	joined := f.workstation("PC2")
	r2, err := f.jobs.RunWinmod(f.ctx, f.admin, jobsInput(joined, "local_secedit_read", `{}`))
	if err != nil {
		t.Fatal(err)
	}
	f.finish(joined, r2, localRead(true, exportInf))
	if _, err := f.svc.PlanLocalSecurity(f.ctx, f.admin, joined, ops); code(err) != "domain_joined" {
		t.Errorf("a plan for a computer joined to a domain: %v", err)
	}
	if m, err := f.svc.LocalSecurityModel(f.ctx, f.tech, joined); err != nil || !m.DomainJoined {
		t.Errorf("a joined computer's model is read-only but readable: %v", err)
	}

	// The computer's own templates and registry policy state need no role.
	st, err := f.svc.AdmxStatus(f.ctx, f.tech, pc)
	if err != nil || st.Listed != 0 {
		t.Errorf("template status of a computer with no role: %v %+v", err, st)
	}
	if _, err := f.svc.AdmxStatus(f.ctx, f.ro, pc); err == nil {
		t.Error("Read-Only read a computer's templates")
	}
	if _, err := f.svc.PolOf(f.ctx, f.tech, pc, LocalGPO); code(err) != "not_read" {
		t.Errorf("local policy state before it was read: %v", err)
	}
}

func jobsInput(dev uuid.UUID, action, params string) jobs.WinmodInput {
	return jobs.WinmodInput{DeviceID: dev, Action: "group_policy." + action, Params: json.RawMessage(params)}
}
