package activedirectory

import (
	"strings"
	"testing"
)

// A missing folder or file ("... does not exist") is never read as a missing directory object.
func TestNotFoundIsOnlyForDirectoryLookups(t *testing.T) {
	for _, name := range []string{"user_get", "group_create", "user_disable"} {
		s := script(name)
		if strings.Contains(s, "does not exist|") || strings.Contains(s, "|does not exist") {
			t.Errorf("%s: a missing path is still read as a missing directory object", name)
		}
		if !strings.Contains(s, "Cannot find an object with identity") {
			t.Errorf("%s lost the directory lookup match", name)
		}
	}
}
