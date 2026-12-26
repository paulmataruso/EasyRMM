package activedirectory

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Resuming is confirmed with the computer's name after a step-up, and its
// script refuses unless DFS Replication's newest word is "paused" (2213).
func TestSysvolResumeIsGuarded(t *testing.T) {
	a, _ := catalog(t).Lookup(actionSysvolResume)
	if !a.Changes || !a.NeedsStepUp() || !a.NeedsConfirm() || !a.SubjectIsDeviceName || a.Permission != rbac.PermADManage {
		t.Errorf("the guards of %s changed", a.Name)
	}
	refuse := strings.Index(a.Script, "$newest[0].Id -ne 2213")
	call := strings.Index(a.Script, "-MethodName ResumeReplication")
	if refuse < 0 || call < refuse {
		t.Error("the script must refuse a volume that is not paused before it resumes")
	}
}
