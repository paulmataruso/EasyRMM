package host

import (
	"archive/tar"
	"compress/gzip"
	"os"
	"path/filepath"
	"testing"
)

// A bundle entry that climbs out of its top directory must be refused, and
// nothing may be written outside the parent directory.
func TestUnpackBundleRefusesPathEscape(t *testing.T) {
	for _, name := range []string{"top/../../evil", "../evil", "/etc/evil", "top/../evil", "top2/x"} {
		dir := t.TempDir()
		parent := filepath.Join(dir, "parent")
		if err := os.Mkdir(parent, 0o755); err != nil {
			t.Fatal(err)
		}
		arc := filepath.Join(dir, "b.tgz")
		f, err := os.Create(arc)
		if err != nil {
			t.Fatal(err)
		}
		gz := gzip.NewWriter(f)
		tw := tar.NewWriter(gz)
		_ = tw.WriteHeader(&tar.Header{Name: name, Typeflag: tar.TypeReg, Mode: 0o644, Size: 1})
		_, _ = tw.Write([]byte("x"))
		_ = tw.Close()
		_ = gz.Close()
		_ = f.Close()
		if _, err := unpackBundle(arc, parent, "top"); err == nil {
			t.Errorf("%q: unpacked", name)
		}
		if _, err := os.Stat(filepath.Join(dir, "evil")); err == nil {
			t.Errorf("%q: wrote outside the parent", name)
		}
		if _, err := os.Stat(filepath.Join(parent, "top")); err == nil {
			t.Errorf("%q: left a bundle directory", name)
		}
	}
}
