//go:build integration

package jobs

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func (f *fixture) setCatalog(a winmod.Action) {
	f.t.Helper()
	cat, err := winmod.NewCatalog(a)
	if err != nil {
		f.t.Fatal(err)
	}
	f.svc.SetWinmod(cat, f.svc.gate, f.svc.sealer)
}

// _credentialKey is the server's: a caller that sends one gets 422 on the live path, and an action that
// SealsCredential gets the key the server chose, in the signed parameters.
func TestWinmodCredentialKeyInjectedAndNeverCallerSent(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.setCatalog(winmodTestAction("defender.sealed", func(a *winmod.Action) {
		a.SealsCredential, a.Permission, a.Freshness = true, rbac.PermDefenderView, time.Hour
	}))
	dev := f.winmodDevice("HQ-LNX", "linux")

	// Without a chooser the action does not run.
	_, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: "defender.sealed", Params: json.RawMessage(`{"name":"x"}`)})
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindUnavailable {
		t.Fatalf("no keystore chooser: %v", err)
	}
	keyID := uuid.New()
	f.svc.SetCredentialKeys(fixedKeys{id: keyID})
	_, err = f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: "defender.sealed",
		Params: json.RawMessage(`{"name":"x","_credentialKey":"somebody-elses"}`)})
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindInvalid || e.Code != winmod.ReservedParameterCode {
		t.Fatalf("a caller-sent _credentialKey: %v, want 422 reserved_parameter", err)
	}
	run, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: "defender.sealed", Params: json.RawMessage(`{"name":"x"}`)})
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(f.str(`SELECT params::text FROM jobs WHERE id = $1`, run.JobID)), &m); err != nil {
		t.Fatal(err)
	}
	ck, _ := m[winmod.ParamCredentialKey].(map[string]any)
	if ck["id"] != keyID.String() || ck["org"] != f.acme.String() || ck["publicKey"] == "" || m["name"] != "x" {
		t.Errorf("params %v", m)
	}
}

// fixedKeys is a CredentialKeys that answers one key.
type fixedKeys struct{ id uuid.UUID }

func (k fixedKeys) CredentialKey(context.Context, uuid.UUID) (uuid.UUID, []byte, error) {
	return k.id, []byte("public-half-of-the-key"), nil
}

// Support files go to the agent with the job, only to an agent that lists job.files.script, pinned by hash.
func TestWinmodScriptFilesDelivered(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.setCatalog(winmodTestAction("defender.with_files", func(a *winmod.Action) {
		a.Files = []winmod.ScriptFile{{Name: "lib.sh", Content: []byte("echo lib\n")}}
		a.Permission, a.Freshness = rbac.PermDefenderView, time.Hour
	}))
	dev := f.winmodDevice("HQ-LNX", "linux")
	in := WinmodInput{DeviceID: dev, Action: "defender.with_files", Params: json.RawMessage(`{"name":"x"}`)}
	if _, err := f.svc.RunWinmod(f.ctx, admin, in); err == nil {
		t.Error("an agent without job.files.script must be refused")
	}
	accepts := []string{agentproto.CapJobPwsh, agentproto.CapJobParams, agentproto.CapJobFilesScript}
	if _, err := f.svc.Poll(f.ctx, dev, accepts); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.RunWinmod(f.ctx, admin, in); err != nil {
		t.Fatal(err)
	}
	resp, err := f.svc.Poll(f.ctx, dev, accepts)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("%v %d", err, len(resp.Jobs))
	}
	p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], dev.String(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Files) != 1 || p.Files[0].Name != "lib.sh" || string(p.Files[0].Content) != "echo lib\n" || p.Files[0].SHA256 != agentproto.HashScript("echo lib\n") {
		t.Errorf("files %+v", p.Files)
	}
}
