package checkpoints

import "testing"

// The skeleton registers nothing yet. The builder replaces this test with the catalogue table (brief, C8).
func TestSkeletonRegistersNothingYet(t *testing.T) {
	if n := len(Actions()); n != 0 {
		t.Fatalf("the skeleton has %d actions; replace this test with TestCatalogueTable", n)
	}
}
