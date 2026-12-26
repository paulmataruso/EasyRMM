package activedirectory

import (
	"os"
	"path/filepath"
	"testing"
)

// testdata/documented holds answers that no real computer gave: the lab is a
// single-domain forest, so a domain with trusts was written from the script and
// Microsoft's description of the trust object and of nltest. Real output
// belongs in testdata/real.
func TestDocumentedTrustOutputParses(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"trust_list", "trust_verify"} {
		raw, err := os.ReadFile(filepath.Join("testdata", "documented", "active_directory."+name+".documented.txt")) //nolint:gosec // G304: a file of this package
		if err != nil {
			t.Fatal(err)
		}
		a, _ := c.Lookup("active_directory." + name)
		res, err := a.ParseResult(string(raw))
		if err != nil || !res.OK {
			t.Errorf("%s: %v %+v", name, err, res.Error)
		}
	}
}

func TestTrustActionsOnlyRead(t *testing.T) {
	for _, a := range trustActions() {
		if a.Changes || a.Destructive || a.Credential {
			t.Errorf("%s: trusts are only read", a.Name)
		}
	}
	verify, _ := catalog(t).Lookup("active_directory.trust_verify")
	for _, ok := range []string{"fabrikam.test", "OLDDOMAIN", "REALM.EXAMPLE"} {
		if _, err := verify.Validate([]byte(`{"partner":"` + ok + `"}`)); err != nil {
			t.Errorf("%s: %v", ok, err)
		}
	}
	for _, bad := range []string{"", "a b", "x;y", "a/b", "$(x)", "-x.test /server:y", "a..b"} {
		if _, err := verify.Validate([]byte(`{"partner":"` + bad + `"}`)); err == nil {
			t.Errorf("%q was accepted", bad)
		}
	}
}
