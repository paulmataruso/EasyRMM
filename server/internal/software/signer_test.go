package software

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"os"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// signedProgram is a signed .exe of the Authenticode tests, and the PKCS #7
// its signature table holds, which .msi and .msix carry the same way.
func signedProgram(t *testing.T) (program, p7 []byte) {
	t.Helper()
	program, err := os.ReadFile("../agents/authenticode/testdata/tiny-rsa.exe")
	if err != nil {
		t.Fatal(err)
	}
	pe := binary.LittleEndian.Uint32(program[0x3c:])
	opt := pe + 24
	dirs := opt + 96
	if binary.LittleEndian.Uint16(program[opt:]) == 0x20b {
		dirs = opt + 112
	}
	addr := binary.LittleEndian.Uint32(program[dirs+32:])
	if addr == 0 {
		t.Fatal("the test program is not signed")
	}
	length := binary.LittleEndian.Uint32(program[addr:])
	return program, program[addr+8 : addr+length]
}

// compoundFile builds the smallest compound file holding one stream in the
// root storage: in ordinary sectors, or in the mini stream when it is small.
func compoundFile(name string, data []byte) []byte {
	const sector, end = 512, 0xFFFFFFFE
	le := binary.LittleEndian
	small := len(data) < 4096
	sectors := (len(data) + sector - 1) / sector
	fat := []uint32{0xFFFFFFFD, end} // the FAT, then the directory
	chain := func(n int) uint32 {
		first := uint32(len(fat))
		for i := 1; i < n; i++ {
			fat = append(fat, uint32(len(fat)+1))
		}
		fat = append(fat, end)
		return first
	}
	var body []byte
	pad := func(b []byte) []byte { return append(b, make([]byte, (sector-len(b)%sector)%sector)...) }
	var start, rootStart, miniFATStart uint32 = 0, end, end
	if small {
		miniFATStart = chain(1)
		var mini []byte
		n := (len(data) + 63) / 64
		for i := 0; i < sector/4; i++ {
			v := uint32(0xFFFFFFFF)
			if i < n-1 {
				v = uint32(i + 1)
			} else if i == n-1 {
				v = end
			}
			mini = le.AppendUint32(mini, v)
		}
		rootStart = chain(sectors)
		body = append(mini, pad(data)...)
	} else {
		start = chain(sectors)
		body = pad(data)
	}
	entry := func(name string, kind byte, first uint32, size int) []byte {
		e := make([]byte, 128)
		u := utf16.Encode([]rune(name))
		for i, c := range u {
			le.PutUint16(e[i*2:], c)
		}
		le.PutUint16(e[64:], uint16(len(u)*2+2))
		e[66] = kind
		le.PutUint32(e[116:], first)
		le.PutUint64(e[120:], uint64(size))
		return e
	}
	dir := pad(append(entry("Root Entry", 5, rootStart, sectors*sector), entry(name, 2, start, len(data))...))
	h := make([]byte, sector)
	copy(h, signatures[agentproto.PackageMSI])
	le.PutUint16(h[0x1E:], 9)
	le.PutUint32(h[0x2C:], 1)
	le.PutUint32(h[0x30:], 1)
	le.PutUint32(h[0x38:], 4096)
	le.PutUint32(h[0x3C:], miniFATStart)
	le.PutUint32(h[0x44:], end)
	for i := 1; i < 109; i++ {
		le.PutUint32(h[0x4C+i*4:], 0xFFFFFFFF)
	}
	var table []byte
	for i := 0; i < sector/4; i++ {
		v := uint32(0xFFFFFFFF)
		if i < len(fat) {
			v = fat[i]
		}
		table = le.AppendUint32(table, v)
	}
	return bytes.Join([][]byte{h, table, dir, body}, nil)
}

func msixFile(t *testing.T, files map[string]string) []byte {
	t.Helper()
	var b bytes.Buffer
	z := zip.NewWriter(&b)
	for name, body := range files {
		w, err := z.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write([]byte(body)); err != nil {
			t.Fatal(err)
		}
	}
	if err := z.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func TestSignerOf(t *testing.T) {
	program, p7 := signedProgram(t)
	check := func(what, kind string, data []byte, state string, named bool) {
		t.Helper()
		got, name := signerOf(kind, bytes.NewReader(data), int64(len(data)))
		if got != state || (name != "") != named {
			t.Errorf("%s: %q %q, want %q", what, got, name, state)
		}
	}
	check("signed exe", "exe", program, SignerSigned, true)
	changed := bytes.Clone(program)
	changed[0x50] ^= 1
	check("changed exe", "exe", changed, SignerInvalid, false)
	check("not a program", "exe", []byte("MZ and nothing"), SignerUnknown, false)

	// The signature of an .msi, in ordinary sectors and in the mini stream.
	long := append(bytes.Clone(p7), make([]byte, 5000)...)
	check("msi", "msi", compoundFile("\x05DigitalSignature", long), SignerRead, true)
	if len(p7) < 4096 {
		check("small msi signature", "msi", compoundFile("\x05DigitalSignature", p7), SignerRead, true)
	}
	check("unsigned msi", "msi", compoundFile("SomethingElse", long), SignerUnsigned, false)
	check("damaged msi", "msi", compoundFile("\x05DigitalSignature", long)[:600], SignerUnknown, false)
	check("garbage signature", "msi", compoundFile("\x05DigitalSignature", []byte("not a signature")), SignerUnknown, false)

	check("msix", "msix", msixFile(t, map[string]string{"AppxSignature.p7x": "PKCX" + string(p7)}), SignerRead, true)
	check("unsigned msix", "msix", msixFile(t, map[string]string{"a": "b"}), SignerUnsigned, false)
	check("deb", "deb", []byte("!<arch>\n"), "", false)
}

// Damaged compound files are refused, never a panic or an endless chain.
func FuzzMSISignature(f *testing.F) {
	f.Add(compoundFile("\x05DigitalSignature", []byte("abc")))
	f.Add(compoundFile("\x05DigitalSignature", make([]byte, 5000)))
	f.Fuzz(func(_ *testing.T, b []byte) {
		_, _ = msiSignature(bytes.NewReader(b), int64(len(b)))
	})
}

func TestMSIXIdentity(t *testing.T) {
	ok := msixFile(t, map[string]string{"AppxManifest.xml": `<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Identity Name="Acme.App" Version="1.2.0.0"/></Package>`})
	name, version, err := msixIdentity(bytes.NewReader(ok), int64(len(ok)))
	if err != nil || name != "Acme.App" || version != "1.2.0.0" {
		t.Errorf("%q %q %v", name, version, err)
	}
	for _, bad := range [][]byte{[]byte("PK\x03\x04"), msixFile(t, map[string]string{"x": "y"}), msixFile(t, map[string]string{"AppxManifest.xml": "<Package/>"})} {
		if _, _, err := msixIdentity(bytes.NewReader(bad), int64(len(bad))); err == nil {
			t.Error("accepted")
		}
	}
}

func TestInstallSettings(t *testing.T) {
	cases := []struct {
		name, kind string
		set        installSettings
		bad        string
	}{
		{"nothing", "exe", installSettings{}, ""},
		{"all of an exe", "exe", installSettings{"/S /D=x", `"C:\A B\u.exe" /S`, "registry", `HKLM\SOFTWARE\A`}, ""},
		{"program is the default", "msi", installSettings{detectKind: "program", detectValue: "x"}, ""},
		{"linux file", "deb", installSettings{detectKind: "file", detectValue: "/usr/bin/a"}, ""},
		{"args on deb", "deb", installSettings{args: "-x"}, "installArgs"},
		{"two lines", "msi", installSettings{args: "a\nb"}, "installArgs"},
		{"long", "msi", installSettings{args: strings.Repeat("a", 1001)}, "installArgs"},
		{"uninstall on msi", "msi", installSettings{uninstall: `C:\u.exe`}, "uninstallRun"},
		{"relative uninstall", "exe", installSettings{uninstall: `u.exe`}, "uninstallRun"},
		{"relative file", "exe", installSettings{detectKind: "file", detectValue: "a.exe"}, "detectValue"},
		{"registry on linux", "rpm", installSettings{detectKind: "registry", detectValue: `HKLM\A`}, "detectKind"},
		{"another hive", "exe", installSettings{detectKind: "registry", detectValue: `HKCU\A`}, "detectValue"},
		{"unknown kind", "exe", installSettings{detectKind: "script", detectValue: "x"}, "detectKind"},
	}
	for _, c := range cases {
		f := apperr.Fields{}
		set := c.set
		set.check(f, c.kind, "Acme.App")
		if (c.bad == "") != (len(f) == 0) || c.bad != "" && f[c.bad] == "" {
			t.Errorf("%s: %v", c.name, f)
		}
	}
	msix := installSettings{detectKind: "file", detectValue: "x"}
	f := apperr.Fields{}
	msix.check(f, "msix", "Acme.App")
	if msix.detectKind != "msix" || msix.detectValue != "Acme.App" || len(f) != 0 {
		t.Errorf("%+v %v", msix, f)
	}
	if got := MaskSecrets(`/qn PIDKEY=AAAA-BBBB password="x y" INSTALLDIR=C:\a`); strings.Contains(got, "AAAA") || strings.Contains(got, "x y") || !strings.Contains(got, `INSTALLDIR=C:\a`) {
		t.Errorf("masked: %s", got)
	}
}
