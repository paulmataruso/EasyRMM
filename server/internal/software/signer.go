package software

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"encoding/xml"
	"errors"
	"io"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agents/authenticode"
)

// Who signed an uploaded Windows installer (ADR-0119). The server never says a
// signer is trusted: it does not check the certificate's chain or revocation,
// and for an .msi or .msix it does not check that the signature covers the
// file either. Windows does that on the device.

// Signer states.
const (
	// SignerSigned is an .exe whose signature covers its bytes.
	SignerSigned = "signed"
	// SignerRead is an .msi or .msix that names a signer; not checked here.
	SignerRead     = "signer_read"
	SignerUnsigned = "unsigned"
	// SignerInvalid is an .exe whose signature does not cover it.
	SignerInvalid = "invalid"
	SignerUnknown = "unknown"
)

// maxSignature bounds the signature read out of an .msi or .msix, and
// maxManifest the manifest read out of an .msix.
const (
	maxSignature = 4 << 20
	maxManifest  = 1 << 20
)

// signerOf reads who signed an installer of size bytes. Installers that carry
// no Authenticode signature by nature (.deb, .rpm) have no state.
func signerOf(kind string, r io.ReaderAt, size int64) (state, name string) {
	var der []byte
	var err error
	switch kind {
	case agentproto.PackageEXE:
		sig, err := authenticode.VerifyReader(r, size)
		switch {
		case err == nil:
			return SignerSigned, certName(sig.Signer.Subject.CommonName, sig.Signer.Subject.Organization)
		case errors.Is(err, authenticode.ErrUnsigned):
			return SignerUnsigned, ""
		case errors.Is(err, authenticode.ErrChanged), errors.Is(err, authenticode.ErrBadSignature):
			return SignerInvalid, ""
		}
		return SignerUnknown, ""
	case agentproto.PackageMSI:
		der, err = msiSignature(r, size)
	case agentproto.PackageMSIX:
		der, err = msixSignature(r, size)
	default:
		return "", ""
	}
	if errors.Is(err, authenticode.ErrUnsigned) {
		return SignerUnsigned, ""
	}
	if err != nil {
		return SignerUnknown, ""
	}
	cert, err := authenticode.SignerCertificate(der)
	if err != nil {
		return SignerUnknown, ""
	}
	return SignerRead, certName(cert.Subject.CommonName, cert.Subject.Organization)
}

func certName(cn string, org []string) string {
	if cn == "" && len(org) > 0 {
		cn = org[0]
	}
	r := []rune(cn)
	if len(r) > 300 {
		r = r[:300]
	}
	// A certificate's name goes into a text column.
	return string(bytes.ReplaceAll([]byte(string(r)), []byte{0}, nil))
}

var errNotPackage = errors.New("software: the package is damaged")

// zipEntry reads one file of a zip, at most limit bytes.
func zipEntry(z *zip.Reader, name string, limit int64) ([]byte, bool, error) {
	for _, f := range z.File {
		if f.Name != name {
			continue
		}
		rc, err := f.Open()
		if err != nil {
			return nil, true, err
		}
		defer func() { _ = rc.Close() }()
		b, err := io.ReadAll(io.LimitReader(rc, limit+1))
		if err == nil && int64(len(b)) > limit {
			err = errNotPackage
		}
		return b, true, err
	}
	return nil, false, nil
}

// msixSignature is the PKCS #7 of an .msix: AppxSignature.p7x after its "PKCX".
func msixSignature(r io.ReaderAt, size int64) ([]byte, error) {
	z, err := zip.NewReader(r, size)
	if err != nil {
		return nil, err
	}
	b, ok, err := zipEntry(z, "AppxSignature.p7x", maxSignature)
	switch {
	case err != nil:
		return nil, err
	case !ok:
		return nil, authenticode.ErrUnsigned
	case !bytes.HasPrefix(b, []byte("PKCX")):
		return nil, errNotPackage
	}
	return b[4:], nil
}

// msixIdentity is the package identity an .msix's manifest names: the name its
// detection and removal use.
func msixIdentity(r io.ReaderAt, size int64) (name, version string, err error) {
	z, err := zip.NewReader(r, size)
	if err != nil {
		return "", "", errNotPackage
	}
	b, ok, err := zipEntry(z, "AppxManifest.xml", maxManifest)
	if err != nil || !ok {
		return "", "", errNotPackage
	}
	var m struct {
		Identity struct {
			Name    string `xml:"Name,attr"`
			Version string `xml:"Version,attr"`
		} `xml:"Identity"`
	}
	if err := xml.Unmarshal(b, &m); err != nil || m.Identity.Name == "" {
		return "", "", errNotPackage
	}
	return m.Identity.Name, m.Identity.Version, nil
}

// An .msi is a compound file (MS-CFB); its signature is the stream
// "\x05DigitalSignature" in the root storage.
const (
	cfbEndOfChain = 0xFFFFFFFE
	cfbFreeSector = 0xFFFFFFFF
	cfbDirEntry   = 128
	// maxCFBSectors bounds the tables and directory that are read: 500 MB in
	// 512-byte sectors.
	maxCFBSectors = 1 << 20
)

type cfb struct {
	r      io.ReaderAt
	size   int64
	sector int
	fat    []uint32
}

func (c *cfb) read(n uint32) ([]byte, error) {
	off := (int64(n) + 1) * int64(c.sector)
	if n >= maxCFBSectors || off+int64(c.sector) > c.size+int64(c.sector)-1 {
		return nil, errNotPackage
	}
	b := make([]byte, c.sector)
	// The last sector of a file may be short.
	if _, err := c.r.ReadAt(b, off); err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	return b, nil
}

// chain reads the sectors from first, at most limit bytes of them. A chain
// longer than the file goes round in a circle.
func (c *cfb) chain(first uint32, limit int) ([]byte, error) {
	limit = int(min(int64(limit), c.size))
	var out []byte
	for n := first; n != cfbEndOfChain; n = c.fat[n] {
		if int64(n) >= int64(len(c.fat)) || len(out) >= limit {
			return nil, errNotPackage
		}
		b, err := c.read(n)
		if err != nil {
			return nil, err
		}
		out = append(out, b...)
	}
	return out, nil
}

func words(b []byte) []uint32 {
	out := make([]uint32, len(b)/4)
	for i := range out {
		out[i] = binary.LittleEndian.Uint32(b[i*4:])
	}
	return out
}

func msiSignature(r io.ReaderAt, size int64) ([]byte, error) {
	h := make([]byte, 512)
	if _, err := r.ReadAt(h, 0); err != nil {
		return nil, errNotPackage
	}
	le := binary.LittleEndian
	shift := le.Uint16(h[0x1E:])
	if shift != 9 && shift != 12 {
		return nil, errNotPackage
	}
	c := &cfb{r: r, size: size, sector: 1 << shift}
	// The FAT's own sectors are listed in the header and then in DIFAT sectors.
	difat := words(h[0x4C:])
	fatSectors := int(le.Uint32(h[0x2C:]))
	// No table has more sectors than the file.
	if fatSectors > maxCFBSectors/(c.sector/4) || int64(fatSectors) > size/int64(c.sector) {
		return nil, errNotPackage
	}
	for next, i := le.Uint32(h[0x44:]), 0; next != cfbEndOfChain && next != cfbFreeSector && len(difat) < fatSectors; i++ {
		b, err := c.read(next)
		if err != nil || i > fatSectors {
			return nil, errNotPackage
		}
		w := words(b)
		difat, next = append(difat, w[:len(w)-1]...), w[len(w)-1]
	}
	if len(difat) < fatSectors {
		return nil, errNotPackage
	}
	for _, n := range difat[:fatSectors] {
		b, err := c.read(n)
		if err != nil {
			return nil, err
		}
		c.fat = append(c.fat, words(b)...)
	}
	dir, err := c.chain(le.Uint32(h[0x30:]), 16<<20)
	if err != nil {
		return nil, err
	}
	var rootStart, start uint32
	var length uint64
	found := false
	for off := 0; off+cfbDirEntry <= len(dir); off += cfbDirEntry {
		e := dir[off : off+cfbDirEntry]
		n := int(le.Uint16(e[64:]))
		switch {
		case e[66] == 5: // the root storage, whose stream holds the small ones
			rootStart = le.Uint32(e[116:])
		case e[66] == 2 && n >= 2 && n <= 64:
			u := make([]uint16, n/2-1)
			for i := range u {
				u[i] = le.Uint16(e[i*2:])
			}
			if string(utf16.Decode(u)) == "\x05DigitalSignature" {
				start, length, found = le.Uint32(e[116:]), le.Uint64(e[120:]), true
			}
		}
	}
	if !found {
		return nil, authenticode.ErrUnsigned
	}
	if length == 0 || length > maxSignature || length > uint64(max(size, 0)) {
		return nil, errNotPackage
	}
	if length >= uint64(le.Uint32(h[0x38:])) {
		b, err := c.chain(start, maxSignature+c.sector)
		if err != nil || uint64(len(b)) < length {
			return nil, errNotPackage
		}
		return b[:length], nil
	}
	// A small stream is in 64-byte sectors inside the root's stream.
	miniFAT, err := c.chain(le.Uint32(h[0x3C:]), 16<<20)
	if err != nil {
		return nil, err
	}
	mini, err := c.chain(rootStart, 64<<20)
	if err != nil {
		return nil, err
	}
	next := words(miniFAT)
	var out []byte
	for n := start; uint64(len(out)) < length; n = next[n] {
		if int64(n) >= int64(len(next)) || (int(n)+1)*64 > len(mini) {
			return nil, errNotPackage
		}
		out = append(out, mini[int(n)*64:(int(n)+1)*64]...)
	}
	return out[:length], nil
}
