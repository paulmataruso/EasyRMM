package activedirectory

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Moving a role is a destructive change of ADR-0134: managed permission, a
// step-up, a confirmation that names the new holder, roles only from the five,
// and no way to ask for a seizure.
func TestRoleMove(t *testing.T) {
	a, ok := catalog(t).Lookup("active_directory.fsmo_move")
	if !ok || a.Permission != rbac.PermADManage || !a.NeedsStepUp() || a.Subject != "target" {
		t.Fatalf("fsmo_move is not a confirmed, stepped-up change of ad.manage: %+v", a.Permission)
	}
	chk, err := a.Validate(json.RawMessage(`{"roles":"pdc,rid","target":"dc2.corp.test"}`))
	if err != nil || chk.Subject != "dc2.corp.test" || chk.Audit["roles"] != "pdc,rid" {
		t.Fatalf("a good request: %v %+v", err, chk)
	}
	for _, bad := range []string{
		`{"roles":"pdc"}`, `{"target":"dc2.corp.test"}`, `{"roles":"","target":"dc2"}`, `{"roles":"pdc,pdc","target":"dc2"}`,
		`{"roles":"all","target":"dc2"}`, `{"roles":"pdc, rid","target":"dc2"}`, `{"roles":"pdc","target":"dc2;x"}`,
		`{"roles":"pdc","target":"dc2","force":true}`,
	} {
		if _, err := a.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("accepted %s", bad)
		}
	}
	for _, line := range strings.Split(a.Script, "\n") {
		if strings.Contains(line, "Move-ADDirectoryServerOperationMasterRole") && strings.Contains(line, "-Force") && !strings.HasPrefix(strings.TrimSpace(line), "#") {
			t.Errorf("the move is forced: %s", line)
		}
	}
}
