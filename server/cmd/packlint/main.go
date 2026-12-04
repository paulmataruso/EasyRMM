// Command packlint is the build check of the compliance content (ADR-0078,
// section 10). It fails when a content file is not in the manifest or does
// not match its hash, when an edition would carry a class it must not, when
// a review is still needed in a commercial build, when NOTICE.generated is
// out of date, when a text field holds a banned marker, or when a pack does
// not validate against the control library.
//
//	go run ./server/cmd/packlint                      check the dev edition
//	go run ./server/cmd/packlint -edition commercial  check what a release carries
//	go run ./server/cmd/packlint -dir <content dir>   check a directory (a built image's, a fixture)
//	go run ./server/cmd/packlint -update              rewrite manifest.json hashes and NOTICE.generated
//	go run ./server/cmd/packlint -genkey -key-file k  make a release signing key (the file is written 0600; the public key is printed)
//	go run ./server/cmd/packlint -sign -key-file k    check the content, then write manifest.sig (key from the file or EASYRMM_PACK_SIGNING_KEY)
//	go run ./server/cmd/packlint -verify -pubkey hex  check that manifest.sig verifies against a public key
package main

import (
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/content"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/packs"
)

func main() { os.Exit(run(os.Args[1:], os.Stdout, os.Stderr)) }

func run(args []string, stdout, stderr io.Writer) int {
	fl := flag.NewFlagSet("packlint", flag.ContinueOnError)
	fl.SetOutput(stderr)
	edition := fl.String("edition", compliance.EditionDev, "build edition to check: dev or commercial")
	dir := fl.String("dir", "", "content directory (default: the embedded content, from the source tree)")
	update := fl.Bool("update", false, "rewrite manifest.json hashes and NOTICE.generated in the content directory")
	sign := fl.Bool("sign", false, "write manifest.sig, the signature of manifest.json, in the content directory")
	genkey := fl.Bool("genkey", false, "make a release signing key and write it to -key-file")
	verify := fl.Bool("verify", false, "check manifest.sig against -pubkey")
	keyFile := fl.String("key-file", "", "the signing key, in hex (-sign: read from it, or from EASYRMM_PACK_SIGNING_KEY; -genkey: written to it)")
	pubKey := fl.String("pubkey", "", "the release public key, in hex, for -verify")
	if err := fl.Parse(args); err != nil {
		return 2
	}
	if *edition != compliance.EditionDev && *edition != compliance.EditionCommercial {
		fmt.Fprintln(stderr, "packlint: edition must be dev or commercial")
		return 2
	}
	fsys := content.FS
	root := *dir
	if root == "" {
		root = "server/internal/compliance/content"
	}
	if *dir != "" || *update || *sign || *verify {
		fsys = os.DirFS(root)
	}
	if *genkey {
		return generateKey(*keyFile, stdout, stderr)
	}
	if *verify {
		if err := content.VerifySignature(fsys, compliance.EditionCommercial, *pubKey); err != nil {
			fmt.Fprintln(stderr, "packlint:", err)
			return 1
		}
		fmt.Fprintln(stdout, "packlint: manifest.sig verifies")
		return 0
	}
	if *sign {
		return signManifest(fsys, root, *keyFile, *edition, stdout, stderr)
	}
	if *update {
		mf, notice, err := content.Update(fsys)
		if err != nil {
			fmt.Fprintln(stderr, "packlint:", err)
			return 1
		}
		for name, b := range map[string][]byte{"manifest.json": mf, "NOTICE.generated": notice} {
			if err := os.WriteFile(filepath.Join(root, name), b, 0o644); err != nil { //nolint:gosec // content files are public
				fmt.Fprintln(stderr, "packlint:", err)
				return 1
			}
		}
		fmt.Fprintln(stdout, "packlint: manifest.json and NOTICE.generated updated")
		return 0
	}
	errs := packs.Lint(fsys, *edition)
	for _, e := range errs {
		fmt.Fprintln(stderr, "packlint:", e)
	}
	if len(errs) > 0 {
		fmt.Fprintf(stderr, "packlint: %d problem(s) for the %s edition\n", len(errs), *edition)
		return 1
	}
	fmt.Fprintf(stdout, "packlint: content is clean for the %s edition\n", *edition)
	return 0
}

// generateKey writes a new signing key to path (never over a file that is there) and prints its public key.
func generateKey(path string, stdout, stderr io.Writer) int {
	if path == "" {
		fmt.Fprintln(stderr, "packlint: -genkey needs -key-file")
		return 2
	}
	priv, pub, err := content.GenerateSigningKey()
	if err != nil {
		fmt.Fprintln(stderr, "packlint:", err)
		return 1
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600) //nolint:gosec // the path the person running packlint named
	if err != nil {
		fmt.Fprintln(stderr, "packlint:", err)
		return 1
	}
	if _, err := f.WriteString(priv + "\n"); err != nil {
		_ = f.Close()
		fmt.Fprintln(stderr, "packlint:", err)
		return 1
	}
	if err := f.Close(); err != nil {
		fmt.Fprintln(stderr, "packlint:", err)
		return 1
	}
	fmt.Fprintln(stdout, "packlint: signing key written to", path, "(keep it; it is not in the source tree)")
	fmt.Fprintln(stdout, "release public key:", pub)
	return 0
}

// signManifest checks the content as the edition's build would, then signs manifest.json and writes manifest.sig.
// The signature covers the manifest, which holds every content file's SHA-256, so it covers the content.
func signManifest(fsys fs.FS, root, keyFile, edition string, stdout, stderr io.Writer) int {
	key := strings.TrimSpace(os.Getenv("EASYRMM_PACK_SIGNING_KEY"))
	if keyFile != "" {
		b, err := os.ReadFile(keyFile) //nolint:gosec // the operator names their own key file
		if err != nil {
			fmt.Fprintln(stderr, "packlint:", err)
			return 1
		}
		key = strings.TrimSpace(string(b))
	}
	if key == "" {
		fmt.Fprintln(stderr, "packlint: -sign needs -key-file or EASYRMM_PACK_SIGNING_KEY")
		return 2
	}
	if errs := packs.Lint(fsys, edition); len(errs) > 0 {
		for _, e := range errs {
			fmt.Fprintln(stderr, "packlint:", e)
		}
		fmt.Fprintln(stderr, "packlint: not signing content that does not pass for the", edition, "edition")
		return 1
	}
	sig, err := content.Sign(fsys, key)
	if err != nil {
		fmt.Fprintln(stderr, "packlint:", err)
		return 1
	}
	if err := os.WriteFile(filepath.Join(root, "manifest.sig"), sig, 0o644); err != nil { //nolint:gosec // content files are public
		fmt.Fprintln(stderr, "packlint:", err)
		return 1
	}
	pub, _ := content.PublicKeyOf(key)
	fmt.Fprintln(stdout, "packlint: manifest.sig written; public key", pub)
	return 0
}
