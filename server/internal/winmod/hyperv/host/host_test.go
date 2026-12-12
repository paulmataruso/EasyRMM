package host

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
)

// The skeleton registers nothing yet. The builder replaces this test with the catalogue table and the alert tests (brief, C8).
func TestSkeletonRegistersNothingYet(t *testing.T) {
	if n := len(Actions()); n != 0 {
		t.Fatalf("the skeleton has %d actions; replace this test with TestCatalogueTable", n)
	}
	if Alerts().Module != modules.HyperV {
		t.Fatal("the alert registration names another module")
	}
}
