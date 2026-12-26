package adaccount_test

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/activedirectory"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/adaccount"
)

// The changes made as the Active Directory account are the ones whose scripts
// take a user: the two that cannot are left to run as the controller.
func TestWrapSkipsChangesThatTakeNoCredential(t *testing.T) {
	var source adaccount.Source
	prepared := map[string]bool{}
	for _, a := range source.Wrap(activedirectory.Actions()) {
		prepared[a.Name] = a.Prepare != nil
	}
	for name, want := range map[string]bool{
		"active_directory.fsmo_move":       true,
		"active_directory.gmsa_create":     true,
		"active_directory.sysvol_resume":   false,
		"active_directory.gmsa_kds_create": false,
	} {
		if got, ok := prepared[name]; !ok || got != want {
			t.Errorf("%s: in the catalog %v, takes the account %v, want %v", name, ok, got, want)
		}
	}
}
