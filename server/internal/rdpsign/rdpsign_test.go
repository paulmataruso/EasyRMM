package rdpsign

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"math/big"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf16"
)

type pki struct {
	root  *x509.Certificate
	inter *x509.Certificate
	leaf  *x509.Certificate
	key   crypto.Signer
}

func mkCert(t *testing.T, tpl, parent *x509.Certificate, pub crypto.PublicKey, signer crypto.Signer) *x509.Certificate {
	t.Helper()
	der, err := x509.CreateCertificate(rand.Reader, tpl, parent, pub, signer)
	if err != nil {
		t.Fatal(err)
	}
	c, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func newPKI(t *testing.T, leafKey crypto.Signer) pki {
	t.Helper()
	rk, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	now := time.Now()
	rootT := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Test Root"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	root := mkCert(t, rootT, rootT, rk.Public(), rk)
	ik, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	interT := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "Test Intermediate"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	inter := mkCert(t, interT, root, ik.Public(), rk)
	leafT := &x509.Certificate{SerialNumber: big.NewInt(0x1234567), Subject: pkix.Name{CommonName: "gw.example.test"}, DNSNames: []string{"gw.example.test"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageCodeSigning}}
	leaf := mkCert(t, leafT, inter, leafKey.Public(), ik)
	return pki{root, inter, leaf, leafKey}
}

var settings = []Setting{
	{"Full Address", "full address:s:dc01-3fa2c1d0"},
	{"Alternate Full Address", "alternate full address:s:dc01-3fa2c1d0"},
	{"GatewayHostname", "gatewayhostname:s:gw.example.test"},
}

func parseSig(t *testing.T, value string) (head []byte, body []byte) {
	t.Helper()
	raw, err := base64.StdEncoding.DecodeString(value)
	if err != nil || len(raw) < 12 {
		t.Fatalf("signature value: %v", err)
	}
	if binary.LittleEndian.Uint32(raw) != 0x00010001 || binary.LittleEndian.Uint32(raw[4:]) != 1 || int(binary.LittleEndian.Uint32(raw[8:])) != len(raw)-12 {
		t.Fatalf("header % x for %d bytes", raw[:12], len(raw))
	}
	return raw[:12], raw[12:]
}

// shape is the nesting of tags with the leaves' lengths dropped, to compare two encodings.
func shape(b []byte) string {
	var out strings.Builder
	for len(b) > 0 {
		tag := b[0]
		n, hdr := int(b[1]), 2
		if n&0x80 != 0 {
			k := n & 0x7f
			n = 0
			for _, c := range b[2 : 2+k] {
				n = n<<8 | int(c)
			}
			hdr = 2 + k
		}
		out.WriteString("(" + string("0123456789abcdef"[tag>>4]) + string("0123456789abcdef"[tag&15]))
		if tag&0x20 != 0 {
			out.WriteString(shape(b[hdr : hdr+n]))
		}
		out.WriteString(")")
		b = b[hdr+n:]
	}
	return out.String()
}

func TestSignECDSAVerifiesWithOpenSSLAndGo(t *testing.T) {
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	p := newPKI(t, k)
	scope, sig, err := Sign(settings, []*x509.Certificate{p.leaf, p.inter, p.root}, k)
	if err != nil {
		t.Fatal(err)
	}
	if scope != "Full Address,Alternate Full Address,GatewayHostname" {
		t.Fatalf("scope %q", scope)
	}
	_, der := parseSig(t, sig)
	content := SignedText(settings, scope)
	// The text is UTF-16LE with the closing NUL, and the lines are in the scope's order.
	u := make([]uint16, len(content)/2)
	for i := range u {
		u[i] = binary.LittleEndian.Uint16(content[2*i:])
	}
	want := "full address:s:dc01-3fa2c1d0\r\nalternate full address:s:dc01-3fa2c1d0\r\ngatewayhostname:s:gw.example.test\r\nsignscope:s:" + scope + "\r\n\x00"
	if got := string(utf16.Decode(u)); got != want {
		t.Fatalf("signed text %q", got)
	}
	// Go: the one signature in the structure verifies over the SHA-256 of the text, and the root is not in the file.
	var outer struct {
		Type    asn1.ObjectIdentifier
		Content asn1.RawValue `asn1:"explicit,tag:0"`
	}
	if rest, err := asn1.Unmarshal(der, &outer); err != nil || len(rest) != 0 {
		t.Fatalf("outer: %v", err)
	}
	var sd struct {
		Version int
		Digests asn1.RawValue
		Encap   asn1.RawValue
		Certs   asn1.RawValue `asn1:"tag:0,implicit"`
		Signers asn1.RawValue
	}
	if _, err := asn1.Unmarshal(outer.Content.Bytes, &sd); err != nil {
		t.Fatalf("signed data: %v", err)
	}
	if got := bytes.Count(sd.Certs.Bytes, p.root.Raw); got != 0 {
		t.Error("the root certificate is in the file")
	}
	if !bytes.Contains(sd.Certs.Bytes, p.leaf.Raw) || !bytes.Contains(sd.Certs.Bytes, p.inter.Raw) {
		t.Error("the leaf and the intermediate must travel with the signature")
	}
	var si struct {
		Version int
		Sid     struct {
			Issuer asn1.RawValue
			Serial *big.Int
		}
		Digest asn1.RawValue
		SigAlg asn1.RawValue
		Sig    []byte
	}
	if _, err := asn1.Unmarshal(sd.Signers.Bytes, &si); err != nil {
		t.Fatalf("signer info: %v", err)
	}
	if !bytes.Equal(si.Sid.Issuer.FullBytes, p.leaf.RawIssuer) || si.Sid.Serial.Cmp(p.leaf.SerialNumber) != 0 {
		t.Error("the signer is named wrongly")
	}
	h := sha256.Sum256(content)
	if !ecdsa.VerifyASN1(k.Public().(*ecdsa.PublicKey), h[:], si.Sig) {
		t.Error("the signature does not verify over the signed text")
	}
	h2 := sha256.Sum256(append(content[:len(content)-2:len(content)-2], 'x', 0))
	if ecdsa.VerifyASN1(k.Public().(*ecdsa.PublicKey), h2[:], si.Sig) {
		t.Error("a changed text verified")
	}
	opensslVerify(t, der, content, p)
}

// opensslVerify has an independent CMS implementation check the same bytes (skipped where openssl is not installed).
func opensslVerify(t *testing.T, der, content []byte, p pki) {
	t.Helper()
	bin, err := exec.LookPath("openssl")
	if err != nil {
		t.Skip("openssl is not installed")
	}
	dir := t.TempDir()
	w := func(name string, b []byte) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, b, 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	sigf, contf := w("sig.der", der), w("content.bin", content)
	rootf := w("root.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: p.root.Raw}))
	cmd := exec.Command(bin, "cms", "-verify", "-binary", "-inform", "DER", "-in", sigf, "-content", contf, "-CAfile", rootf, "-purpose", "any", "-out", filepath.Join(dir, "out"), "-no_check_time") //nolint:gosec // a test running the installed openssl on its own files
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("openssl cms -verify: %v\n%s", err, out)
	}
	cmd = exec.Command(bin, "cms", "-verify", "-binary", "-inform", "DER", "-in", sigf, "-content", w("bad.bin", append(append([]byte{}, content...), 'x', 0)), "-CAfile", rootf, "-purpose", "any", "-out", filepath.Join(dir, "out2"), "-no_check_time") //nolint:gosec // as above
	if err := cmd.Run(); err == nil {
		t.Error("openssl verified a different text")
	}
}

func TestSignRSAVerifiesWithOpenSSL(t *testing.T) {
	k, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	p := newPKI(t, k)
	scope, sig, err := Sign(settings, []*x509.Certificate{p.leaf, p.inter}, k)
	if err != nil {
		t.Fatal(err)
	}
	_, der := parseSig(t, sig)
	opensslVerify(t, der, SignedText(settings, scope), p)
}

// The structure matches the one the method of nfedera/rdpsign (openssl smime -sign -binary -noattr -nosmimecap) made for the
// spike's signed files, which mstsc accepted: the same tags in the same order. Only the certificates and the signature differ.
func TestShapeMatchesTheSignatureMstscAccepted(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("testdata", "M-5a.rdp"))
	if err != nil {
		t.Fatal(err)
	}
	u := make([]uint16, 0, len(raw)/2)
	for i := 2; i+1 < len(raw); i += 2 { // after the byte order mark
		u = append(u, binary.LittleEndian.Uint16(raw[i:]))
	}
	var value string
	for _, l := range strings.Split(string(utf16.Decode(u)), "\n") {
		l = strings.TrimRight(l, "\r")
		if v, ok := strings.CutPrefix(l, "signature:s:"); ok {
			value = v
		}
	}
	_, theirs := parseSig(t, value)
	k, _ := rsa.GenerateKey(rand.Reader, 2048)
	p := newPKI(t, k)
	_, sig, err := Sign(settings, []*x509.Certificate{p.leaf}, k)
	if err != nil {
		t.Fatal(err)
	}
	_, ours := parseSig(t, sig)
	// The certificates' insides differ; the header and the signer info must not.
	head := func(s string) string { return s[:strings.Index(s, "(a0(30(30(a0")] }
	// The issuer's name strings may be printable or UTF-8 strings.
	tail := func(s string) string {
		return strings.NewReplacer("(13)", "(s)", "(0c)", "(s)").Replace(s[strings.LastIndex(s, "(31(30(02)"):])
	}
	so, st := shape(ours), shape(theirs)
	if head(so) != head(st) || tail(so) != tail(st) {
		t.Errorf("shape\nours   %s\ntheirs %s", so, st)
	}
}

func TestRefusals(t *testing.T) {
	_, ed, _ := ed25519.GenerateKey(rand.Reader)
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	p := newPKI(t, k)
	if _, _, err := Sign(settings, []*x509.Certificate{p.leaf}, ed); !errors.Is(err, ErrUnsupportedKey) {
		t.Errorf("ed25519: %v", err)
	}
	k384, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if _, _, err := Sign(settings, []*x509.Certificate{p.leaf}, k384); !errors.Is(err, ErrUnsupportedKey) {
		t.Errorf("P-384: %v", err)
	}
	small, _ := rsa.GenerateKey(rand.Reader, 1024)
	if _, _, err := Sign(settings, []*x509.Certificate{p.leaf}, small); !errors.Is(err, ErrUnsupportedKey) {
		t.Errorf("RSA 1024: %v", err)
	}
	if _, _, err := Sign(settings, nil, k); !errors.Is(err, ErrUnsupportedKey) {
		t.Errorf("no certificate: %v", err)
	}
	if _, _, err := Sign(nil, []*x509.Certificate{p.leaf}, k); err == nil {
		t.Error("nothing to sign")
	}
	for _, bad := range []Setting{{"A,B", "a:s:b"}, {"", "a:s:b"}, {"A", "a:s:b\r\nc:s:d"}, {"A", "a:s:b\x00"}} {
		if _, _, err := Sign([]Setting{bad}, []*x509.Certificate{p.leaf}, k); err == nil {
			t.Errorf("accepted %#v", bad)
		}
	}
	if Signable(nil, k) || Signable(p.leaf, nil) {
		t.Error("Signable with nothing")
	}
}

func TestSignableChecksExtKeyUsage(t *testing.T) {
	// A certificate restricted to TLS server authentication (the one a web server holds) must not sign: mstsc calls such a file
	// corrupted. A code-signing certificate, or one with no extended key usage restriction, may sign.
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	now := time.Now()
	caT := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "CA"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	ca := mkCert(t, caT, caT, k.Public(), k)
	leaf := func(eku []x509.ExtKeyUsage) *x509.Certificate {
		lk, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		tpl := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: "leaf"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), ExtKeyUsage: eku}
		return mkCert(t, tpl, ca, lk.Public(), k)
	}
	server := leaf([]x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth})
	code := leaf([]x509.ExtKeyUsage{x509.ExtKeyUsageCodeSigning})
	both := leaf([]x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageCodeSigning})
	none := leaf(nil)
	if Signable(server, k) {
		t.Error("a TLS server-authentication certificate must not be signable")
	}
	if !Signable(code, k) || !Signable(both, k) || !Signable(none, k) {
		t.Error("a code-signing certificate, or one with no EKU restriction, must be signable")
	}
	if _, _, err := Sign(settings, []*x509.Certificate{server}, k); !errors.Is(err, ErrUnsupportedKey) {
		t.Errorf("Sign with a server-authentication certificate: %v", err)
	}
}

func TestLongChainUsesLongLengths(t *testing.T) {
	// A chain over 64 KiB would need the 4 byte length form; three certificates need the 3 byte one. Both parse.
	for _, n := range []int{10, 200, 70000} {
		b := tlv(0x04, make([]byte, n))
		var v []byte
		if _, err := asn1.Unmarshal(b, &v); err != nil || len(v) != n {
			t.Errorf("length %d: %v", n, err)
		}
	}
}
