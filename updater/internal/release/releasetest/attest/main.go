// Command attest signs a build's manifest with a Sigstore instance made for
// one test run, for the console upgrade test (scripts/e2e/console-upgrade.sh):
//
//	attest <manifest.json> <trusted-root.json>
//
// It writes <manifest.json>.sigstore.json beside the manifest, and the
// instance's trusted root, which only an updater built with the tag
// updatertest reads. The claims are those the workflow that publishes the
// manifest's version would have; only the root of trust differs.
package main

import (
	"fmt"
	"os"
	"path/filepath"

	"github.com/paulmataruso/easyrmm/updater/internal/release"
	"github.com/paulmataruso/easyrmm/updater/internal/release/releasetest"
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: attest <manifest.json> <trusted-root.json>")
		os.Exit(2)
	}
	if err := attest(os.Args[1], os.Args[2]); err != nil {
		fmt.Fprintln(os.Stderr, "attest:", err)
		os.Exit(1)
	}
}

func attest(manifestPath, rootPath string) error {
	manifest, err := os.ReadFile(manifestPath) //nolint:gosec // the test's own file
	if err != nil {
		return err
	}
	m, err := release.ParseManifest(manifest)
	if err != nil {
		return err
	}
	sigstore, err := releasetest.New()
	if err != nil {
		return err
	}
	root, err := sigstore.TrustedRootJSON()
	if err != nil {
		return err
	}
	bundle, err := sigstore.Attest(releasetest.For(m.Version, m.Commit),
		releasetest.File{Name: filepath.Base(manifestPath), Contents: manifest})
	if err != nil {
		return err
	}
	if err := os.WriteFile(rootPath, root, 0o644); err != nil { //nolint:gosec // public key material
		return err
	}
	return os.WriteFile(manifestPath+".sigstore.json", bundle, 0o644) //nolint:gosec // published beside the manifest
}
