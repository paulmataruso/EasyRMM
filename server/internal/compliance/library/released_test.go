package library_test

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"sort"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/content"
)

var updateReleased = flag.Bool("update", false, "add the shipped controls missing from content/released_hashes.json")

const releasedFile = "../content/released_hashes.json"

// releasedSums names each shipped control the way the loader judges it: id@version, and the SHA-256 of the control's
// json.Marshal body (load.go, storeLibrary).
func releasedSums(t *testing.T) map[string]string {
	t.Helper()
	out := map[string]string{}
	for _, f := range embeddedLibrary(t) {
		for _, c := range f.Controls {
			b, err := json.Marshal(c)
			if err != nil {
				t.Fatal(err)
			}
			out[fmt.Sprintf("%s@%d", c.ID, c.Version)] = content.Sum(b)
		}
	}
	return out
}

// TestReleasedHashes refuses a shipped control whose body changed under a version that was released. The loader refuses it
// at every server start ("changed without a version bump") and stops the whole library, so the content never reaches an
// upgraded server. A changed control takes the next version (windowsVersions in library.go).
func TestReleasedHashes(t *testing.T) {
	shipped := releasedSums(t)
	var released map[string]string
	b, err := os.ReadFile(releasedFile)
	if err != nil && !*updateReleased {
		t.Fatal(err)
	}
	if err == nil {
		if err := json.Unmarshal(b, &released); err != nil {
			t.Fatalf("%s: %v", releasedFile, err)
		}
	}
	if released == nil {
		released = map[string]string{}
	}
	keys := make([]string, 0, len(shipped))
	for k := range shipped {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	added := false
	for _, k := range keys {
		want, ok := released[k]
		switch {
		case !ok && *updateReleased:
			released[k] = shipped[k]
			added = true
		case !ok:
			t.Errorf("control %s is new: record it with go test ./server/internal/compliance/library -run TestReleasedHashes -update", k)
		case want != shipped[k]:
			t.Errorf("control %s changed after it was released: bump its version (windowsVersions in library/library.go, or the control's Version for Linux), "+
				"regenerate with go run ./server/cmd/genlibrary and go run ./server/cmd/packlint -update, then run this test with -update", k)
		}
	}
	if added {
		out, err := json.MarshalIndent(released, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(releasedFile, append(out, '\n'), 0o644); err != nil { //nolint:gosec // content files are public
			t.Fatal(err)
		}
	}
}
