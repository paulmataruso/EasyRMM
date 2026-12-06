package sshkeys

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"encoding/pem"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestGenerateEachType(t *testing.T) {
	cases := []struct {
		typ      string
		bits     int
		wantType string
		wantBits int
		prefix   string
	}{
		{"", 0, TypeEd25519, 256, "ssh-ed25519 "},
		{"ed25519", 0, TypeEd25519, 256, "ssh-ed25519 "},
		{"ecdsa", 0, TypeECDSA, 256, "ecdsa-sha2-nistp256 "},
		{"ecdsa", 384, TypeECDSA, 384, "ecdsa-sha2-nistp384 "},
		{"ecdsa", 521, TypeECDSA, 521, "ecdsa-sha2-nistp521 "},
		{"rsa", 0, TypeRSA, 3072, "ssh-rsa "},
	}
	for _, c := range cases {
		m, err := generate(c.typ, c.bits, "ops key")
		if err != nil {
			t.Fatalf("%s/%d: %v", c.typ, c.bits, err)
		}
		if m.keyType != c.wantType || m.bits != c.wantBits || !strings.HasPrefix(m.public, c.prefix) {
			t.Errorf("%s/%d: got %s %d %.25s", c.typ, c.bits, m.keyType, m.bits, m.public)
		}
		// The private text is a real OpenSSH key of the same fingerprint, and
		// none of it is in what is stored in the open.
		signer, err := ssh.ParsePrivateKey(m.private)
		if err != nil || ssh.FingerprintSHA256(signer.PublicKey()) != m.fingerprint {
			t.Errorf("%s/%d: the private key does not match: %v", c.typ, c.bits, err)
		}
		if strings.Contains(m.public+m.fingerprint, "PRIVATE") || strings.Contains(m.public, " ops key") {
			t.Errorf("%s/%d: public record %q", c.typ, c.bits, m.public)
		}
	}
	for _, bad := range []struct {
		typ  string
		bits int
	}{{"rsa", 1024}, {"rsa", 2048}, {"ecdsa", 224}, {"dsa", 0}, {"ed448", 0}} {
		if _, err := generate(bad.typ, bad.bits, ""); err == nil {
			t.Errorf("%s/%d was made", bad.typ, bad.bits)
		}
	}
}

func TestImportPrivate(t *testing.T) {
	src, err := generate("ed25519", 0, "")
	if err != nil {
		t.Fatal(err)
	}
	m, err := parsePrivate(string(src.private), "kept")
	if err != nil || m.fingerprint != src.fingerprint {
		t.Fatalf("OpenSSH form: %v", err)
	}

	// PEM forms of ECDSA and RSA, and PKCS#8, come in as OpenSSH text.
	ek, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	der, _ := x509.MarshalECPrivateKey(ek)
	rk, _ := rsa.GenerateKey(rand.Reader, 2048)
	p8, _ := x509.MarshalPKCS8PrivateKey(rk)
	for name, text := range map[string]string{
		"ec pem":  string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der})),
		"rsa pem": string(pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(rk)})),
		"pkcs8":   string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: p8})),
	} {
		m, err := parsePrivate(text, "")
		if err != nil || !strings.Contains(string(m.private), "OPENSSH PRIVATE KEY") {
			t.Errorf("%s: %v", name, err)
		}
	}

	// Refused: garbage, a passphrase, a public key given as private, too
	// small an RSA key and too much text.
	small, _ := rsa.GenerateKey(rand.Reader, 1024)
	protected, err := ssh.MarshalPrivateKeyWithPassphrase(ek, "", []byte("secret"))
	if err != nil {
		t.Fatal(err)
	}
	for name, text := range map[string]string{
		"garbage":   "-----BEGIN OPENSSH PRIVATE KEY-----\nnot a key\n-----END OPENSSH PRIVATE KEY-----\n",
		"empty":     "",
		"public":    src.public,
		"protected": string(pem.EncodeToMemory(protected)),
		"small rsa": string(pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(small)})),
		"huge":      strings.Repeat("A", maxPrivateText+1),
	} {
		_, err := parsePrivate(text, "")
		if _, ok := apperr.As(err); !ok {
			t.Errorf("%s: not refused as invalid input: %v", name, err)
		}
	}
	// What is said about a rejected key never repeats its text.
	_, err = parsePrivate("-----BEGIN OPENSSH PRIVATE KEY-----\nSECRETBODY\n-----END OPENSSH PRIVATE KEY-----", "")
	if err == nil || strings.Contains(err.Error(), "SECRETBODY") {
		t.Errorf("the refusal repeats the key: %v", err)
	}
}

func TestImportPublic(t *testing.T) {
	src, _ := generate("ecdsa", 0, "")
	m, c, err := parsePublic(src.public + " alice@laptop")
	if err != nil || m.fingerprint != src.fingerprint || c != "alice@laptop" || m.private != nil {
		t.Fatalf("a plain line: %v %q", err, c)
	}
	for name, line := range map[string]string{
		"options":  `command="/bin/true" ` + src.public,
		"from":     `from="10.0.0.1" ` + src.public,
		"two":      src.public + "\n" + src.public,
		"empty":    "  ",
		"nonsense": "ssh-ed25519 AAAA",
		"long":     strings.Repeat("a", 5000),
	} {
		if _, _, err := parsePublic(line); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}
