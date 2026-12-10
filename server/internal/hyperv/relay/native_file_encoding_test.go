package relay

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The file is UTF-16LE with a byte order mark, signed or not: the encoding of the signed files mstsc accepted (spike run M-5).
func TestFilesAreUTF16LEWithABOM(t *testing.T) {
	ec, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	chain, _ := testChain(t, ec)
	for name, in := range goldenInputs() {
		for what, build := range map[string]FileBuilder{
			"plain":  DefaultFileBuilder,
			"signed": NewFileBuilder(func(string) ([]*x509.Certificate, crypto.Signer, error) { return chain, ec, nil }),
		} {
			_, b, err := build(in)
			if err != nil || len(b) < 4 || b[0] != 0xff || b[1] != 0xfe || len(b)%2 != 0 {
				t.Fatalf("%s/%s: %v", name, what, err)
			}
			text := FileText(b)
			if !strings.HasPrefix(text, "full address:s:") || !strings.HasSuffix(text, "\r\n") || strings.ContainsRune(text, 0xfeff) {
				t.Errorf("%s/%s: %q", name, what, text)
			}
			for i := 2; i < len(b); i += 2 {
				if b[i] == 0 && b[i+1] == 0 {
					t.Fatalf("%s/%s: a NUL character in the file", name, what)
				}
			}
			if what == "signed" && in.Kind == hvaccess.KindConsole {
				for _, must := range []string{"PCB", "Server Port", "Negotiate Security Layer"} {
					if !strings.Contains(","+fieldOf(text, "signscope:s:")+",", ","+must+",") {
						t.Errorf("%s: %s is not in the signed scope (mstsc refuses that file as corrupt)", name, must)
					}
				}
			}
		}
	}
}
