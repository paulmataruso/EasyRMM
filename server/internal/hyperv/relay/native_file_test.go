package relay

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/rdpsign"
)

// goldenToken is a token in the right form (ergw1_ and 43 base64url characters); it is a fixture, not a secret.
const goldenToken = "ergw1_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789-_AbCdE"

var goldenNow = time.Date(2026, 12, 8, 14, 5, 0, 0, time.UTC)

func goldenInputs() map[string]FileInput {
	return map[string]FileInput{
		"device": {Kind: hvaccess.KindDeviceRDP, Label: Label("DC01", "3fa2c1d0-1111-2222-3333-444455556666"), Gateway: "rmm.example.org", Token: goldenToken, Now: goldenNow},
		"guest": {Kind: hvaccess.KindGuestRDP, Label: Label("SQL 02 (prod)", "9b8c7d6e-1111-2222-3333-444455556666"), Gateway: "rmm.example.org", Token: goldenToken, Clipboard: true,
			Now: goldenNow},
		"console": {Kind: hvaccess.KindConsole, Label: Label("hv-win-a", "8cbfa836-9d48-45a7-a280-dac6cfffcba2"), Gateway: "rmm.example.org", Token: goldenToken,
			VMID: "8CBFA836-9D48-45A7-A280-DAC6CFFCBA2B", Username: `HV1\EasyRMM-C-1a2b3c4d`, Now: goldenNow},
	}
}

// The three kinds of file, byte for byte. Run with UPDATE_GOLDEN=1 to rewrite them after a deliberate change.
func TestFileGoldens(t *testing.T) {
	for name, in := range goldenInputs() {
		fileName, body, err := DefaultFileBuilder(in)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		path := filepath.Join("testdata", "golden", name+".rdp")
		if os.Getenv("UPDATE_GOLDEN") != "" {
			if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(path, body, 0o600); err != nil {
				t.Fatal(err)
			}
		}
		want, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("%s: %v (UPDATE_GOLDEN=1 writes the goldens)", name, err)
		}
		if string(body) != string(want) {
			t.Errorf("%s differs from its golden:\n%s\nwant:\n%s", name, body, want)
		}
		if !strings.HasPrefix(fileName, in.Label+"-20261208-1405") || !strings.HasSuffix(fileName, ".rdp") {
			t.Errorf("%s: file name %q", name, fileName)
		}
	}
}

// Every kind is the same builder: the lines every file has, in the same order, and the ones only a console has.
func TestOneBuilderForThreeKinds(t *testing.T) {
	common := []string{"full address:s:", "alternate full address:s:", "server port:i:", "gatewayhostname:s:", "gatewayusagemethod:i:1", "gatewayprofileusagemethod:i:1",
		"gatewaycredentialssource:i:5", "gatewayaccesstoken:s:ergw1_", "promptcredentialonce:i:0", "authentication level:i:0", "prompt for credentials:i:1",
		"autoreconnection enabled:i:", "redirectclipboard:i:", "redirectprinters:i:0", "redirectcomports:i:0", "redirectsmartcards:i:0", "drivestoredirect:s:"}
	for name, in := range goldenInputs() {
		_, body, _ := DefaultFileBuilder(in)
		lines := strings.Split(strings.TrimSuffix(FileText(body), "\r\n"), "\r\n")
		for i, want := range common {
			if !strings.HasPrefix(lines[i], want) {
				t.Errorf("%s line %d is %q, want %q", name, i, lines[i], want)
			}
		}
		text := FileText(body)
		isConsole := in.Kind == hvaccess.KindConsole
		if isConsole != strings.Contains(text, "pcb:s:") || isConsole != strings.Contains(text, "negotiate security layer:i:0") {
			t.Errorf("%s: the pre-connection string is for the console only", name)
		}
		if strings.Contains(strings.ToLower(text), "password") {
			t.Errorf("%s: a password in the file", name)
		}
		// A temporary account ends with its session, so its file does not reconnect.
		want := "autoreconnection enabled:i:1\r\n"
		if in.Username != "" {
			want = "autoreconnection enabled:i:0\r\n"
		}
		if !strings.Contains(text, want) {
			t.Errorf("%s: want %q", name, want)
		}
		if strings.Contains(text, "username:") != (in.Username != "") {
			t.Errorf("%s: username line", name)
		}
	}
	if _, body, _ := DefaultFileBuilder(goldenInputs()["console"]); !strings.Contains(FileText(body), "pcb:s:8cbfa836-9d48-45a7-a280-dac6cffcba2b\r\n") {
		t.Errorf("the pcb is the VM ID in lower case:\n%s", FileText(body))
	}
}

// Computers with one name, in two organizations, get two labels; a hostile name makes a label of letters, digits and dashes.
func TestLabelsCollideNever(t *testing.T) {
	a := Label("FILESRV", "11111111-0000-0000-0000-000000000000")
	b := Label("FILESRV", "22222222-0000-0000-0000-000000000000")
	if a == b || a != "filesrv-11111111" {
		t.Errorf("%q %q", a, b)
	}
	for _, hostile := range []string{"a\r\nusername:s:evil", "x\x00y", "рабочий-стол", "<script>", "a b:c;d", "\u202etxt.exe", strings.Repeat("é", 300)} {
		l := Label(hostile, "abcdef0123456789")
		if len(l) > hvaccess.NativeLimitLabelMax || strings.Trim(l, "abcdefghijklmnopqrstuvwxyz0123456789-") != "" {
			t.Errorf("label %q for %q", l, hostile)
		}
		if _, body, err := DefaultFileBuilder(FileInput{Kind: hvaccess.KindDeviceRDP, Label: l, Gateway: "rmm.example.org", Token: goldenToken}); err != nil || strings.Count(FileText(body), "\r\n") != 17 {
			t.Errorf("label %q: %v", l, err)
		}
	}
}

func testChain(t *testing.T, key crypto.Signer) ([]*x509.Certificate, *x509.Certificate) {
	t.Helper()
	rk, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	now := time.Now()
	rootT := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Root"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	rootDER, _ := x509.CreateCertificate(rand.Reader, rootT, rootT, rk.Public(), rk)
	root, _ := x509.ParseCertificate(rootDER)
	leafT := &x509.Certificate{SerialNumber: big.NewInt(77), Subject: pkix.Name{CommonName: "rmm.example.org"}, NotBefore: now.Add(-time.Hour), NotAfter: now.Add(time.Hour)}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafT, root, key.Public(), rk)
	if err != nil {
		t.Fatal(err)
	}
	leaf, _ := x509.ParseCertificate(leafDER)
	return []*x509.Certificate{leaf}, root
}

func fieldOf(body, key string) string {
	for _, l := range strings.Split(body, "\r\n") {
		if v, ok := strings.CutPrefix(l, key); ok {
			return v
		}
	}
	return ""
}

// A signed file: the scope, with PCB inside it for a console; the signature verifies over the lines in the scope's order; and
// every other line of the file is what the unsigned file has.
func TestSignedFiles(t *testing.T) {
	ec, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	rk, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	for _, kt := range []struct {
		name string
		key  crypto.Signer
	}{{"ecdsa", ec}, {"rsa", rk}} {
		chain, _ := testChain(t, kt.key)
		var asked string
		build := NewFileBuilder(func(g string) ([]*x509.Certificate, crypto.Signer, error) { asked = g; return chain, kt.key, nil })
		for name, in := range goldenInputs() {
			_, signed, err := build(in)
			if err != nil {
				t.Fatalf("%s/%s: %v", kt.name, name, err)
			}
			_, plain, _ := DefaultFileBuilder(in)
			body := FileText(signed)
			if asked != in.Gateway {
				t.Errorf("the signer was asked for %q", asked)
			}
			if !strings.HasPrefix(body, FileText(plain)) {
				t.Fatalf("%s/%s: the lines before the signature changed:\n%s", kt.name, name, body)
			}
			scope := fieldOf(body, "signscope:s:")
			wantScope := "Full Address,Alternate Full Address,"
			if in.Kind == hvaccess.KindConsole {
				wantScope += "PCB,"
			}
			wantScope += "Server Port,"
			if in.Kind == hvaccess.KindConsole {
				wantScope += "Negotiate Security Layer,"
			}
			wantScope += "GatewayHostname,GatewayUsageMethod,GatewayProfileUsageMethod,GatewayCredentialsSource"
			if scope != wantScope {
				t.Errorf("%s/%s: scope %q, want %q", kt.name, name, scope, wantScope)
			}
			// What mstsc does: take the named lines from the file, in the scope's order, and check the signature over them.
			var set []rdpsign.Setting
			for _, n := range strings.Split(scope, ",") {
				key := map[string]string{"Full Address": "full address:s:", "Alternate Full Address": "alternate full address:s:", "PCB": "pcb:s:", "Server Port": "server port:i:",
					"Negotiate Security Layer": "negotiate security layer:i:", "GatewayHostname": "gatewayhostname:s:", "GatewayUsageMethod": "gatewayusagemethod:i:",
					"GatewayProfileUsageMethod": "gatewayprofileusagemethod:i:", "GatewayCredentialsSource": "gatewaycredentialssource:i:"}[n]
				set = append(set, rdpsign.Setting{Name: n, Line: key + fieldOf(body, key)})
			}
			verifyFileSignature(t, fieldOf(body, "signature:s:"), rdpsign.SignedText(set, scope), kt.key.Public())
			// The token and the account are outside the scope; the token is not in the signed text.
			if strings.Contains(scope, "Token") || strings.Contains(scope, "UserName") {
				t.Errorf("%s/%s: the token or the account is in the scope", kt.name, name)
			}
			// A changed scoped value no longer verifies.
			set[0].Line += "x"
			if verifyErr(fieldOf(body, "signature:s:"), rdpsign.SignedText(set, scope), kt.key.Public()) == nil {
				t.Errorf("%s/%s: a changed address still verified", kt.name, name)
			}
		}
	}
}

func verifyErr(value string, text []byte, pub crypto.PublicKey) error {
	raw, err := base64.StdEncoding.DecodeString(value)
	if err != nil || len(raw) < 12 {
		return errors.New("not a signature")
	}
	var outer struct {
		Type    asn1.ObjectIdentifier
		Content asn1.RawValue `asn1:"explicit,tag:0"`
	}
	if _, err := asn1.Unmarshal(raw[12:], &outer); err != nil {
		return err
	}
	var sd struct {
		Version int
		Digests asn1.RawValue
		Encap   asn1.RawValue
		Certs   asn1.RawValue `asn1:"tag:0,implicit"`
		Signers asn1.RawValue
	}
	if _, err := asn1.Unmarshal(outer.Content.Bytes, &sd); err != nil {
		return err
	}
	var si struct {
		Version int
		Sid     asn1.RawValue
		Digest  asn1.RawValue
		SigAlg  asn1.RawValue
		Sig     []byte
	}
	if _, err := asn1.Unmarshal(sd.Signers.Bytes, &si); err != nil {
		return err
	}
	h := sha256.Sum256(text)
	switch k := pub.(type) {
	case *ecdsa.PublicKey:
		if !ecdsa.VerifyASN1(k, h[:], si.Sig) {
			return errors.New("bad signature")
		}
	case *rsa.PublicKey:
		return rsa.VerifyPKCS1v15(k, crypto.SHA256, h[:], si.Sig)
	}
	return nil
}

func verifyFileSignature(t *testing.T, value string, text []byte, pub crypto.PublicKey) {
	t.Helper()
	if err := verifyErr(value, text, pub); err != nil {
		t.Errorf("the file's signature does not verify: %v", err)
	}
}

// A signer that fails, has a key mstsc was not shown, or gives nothing, leaves a file that is still good, only unsigned.
func TestUnsignedWhenTheSignerCannot(t *testing.T) {
	in := goldenInputs()["device"]
	_, plain, _ := DefaultFileBuilder(in)
	ed384, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	chain384, _ := testChain(t, ed384)
	for name, sign := range map[string]FileSigner{
		"error": func(string) ([]*x509.Certificate, crypto.Signer, error) {
			return nil, nil, errors.New("no certificate yet")
		},
		"empty":   func(string) ([]*x509.Certificate, crypto.Signer, error) { return nil, nil, nil },
		"P-384":   func(string) ([]*x509.Certificate, crypto.Signer, error) { return chain384, ed384, nil },
		"nil key": func(string) ([]*x509.Certificate, crypto.Signer, error) { return chain384, nil, nil },
	} {
		_, body, err := NewFileBuilder(sign)(in)
		if err != nil || FileText(body) != FileText(plain) || strings.Contains(FileText(body), "signature:") {
			t.Errorf("%s: %v\n%s", name, err, FileText(body))
		}
	}
	// Nothing in a signature line breaks the file's line structure.
	ec, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	chain, _ := testChain(t, ec)
	_, body, _ := NewFileBuilder(func(string) ([]*x509.Certificate, crypto.Signer, error) { return chain, ec, nil })(in)
	for _, l := range strings.Split(strings.TrimSuffix(FileText(body), "\r\n"), "\r\n") {
		if strings.Count(l, ":") < 2 || strings.ContainsAny(l, "\x00\n") {
			t.Errorf("line %q", l)
		}
	}
}
