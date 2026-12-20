// Package rdpsign signs a .rdp file the way Windows' rdpsign.exe does, so that mstsc shows the publisher instead of
// "Unknown remote connection" (ADR-0107, decision D-G16).
//
// The signature is one detached CMS SignedData (RFC 5652), DER encoded, over the UTF-16LE text of the settings named in
// "signscope", in the order of the scope, each ending in CR LF, then the "signscope:s:" line itself and a final NUL character.
// There are no signed attributes: the signature is made over the SHA-256 digest of that text. The signature value is the
// base64 of a 12 byte header (0x00010001, 0x00000001, the CMS length; each a little-endian DWORD) and the CMS. It follows the
// method of nfedera/rdpsign and was accepted by mstsc 10.0.26100 with RSA 2048 and ECDSA P-256 signers (the
// wave-0 spike of ADR-0107, run M-5).
//
// Only the signer's own certificate chain travels in the file: the leaf and any intermediate, never the root.
package rdpsign

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/asn1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"math/big"
	"strings"
	"unicode/utf16"
)

// ErrUnsupportedKey is returned for a key this package does not sign with (only RSA of 2048 bits or more and ECDSA P-256 are
// proven with mstsc).
var ErrUnsupportedKey = errors.New("rdpsign: the key is not RSA or ECDSA P-256")

// Setting is one line of the signed scope: its name in the scope list and its full line ("key:t:value").
type Setting struct {
	Name string
	Line string
}

var (
	oidSignedData  = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 7, 2}
	oidData        = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 7, 1}
	oidSHA256      = asn1.ObjectIdentifier{2, 16, 840, 1, 101, 3, 4, 2, 1}
	oidECDSASHA256 = asn1.ObjectIdentifier{1, 2, 840, 10045, 4, 3, 2}
	oidRSA         = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 1, 1}
)

// canSignCode says whether the certificate may sign code: it has no extended key usage restriction (valid for any purpose), or
// one that allows code signing. mstsc rejects a signed .rdp whose signer is a TLS-server-authentication certificate — the one a
// web server holds — as "This RDP File is corrupted", so such a certificate must not sign (an unsigned file opens with only an
// "unknown publisher" prompt). A certificate restricted to server authentication is the case this keeps out.
func canSignCode(c *x509.Certificate) bool {
	if len(c.ExtKeyUsage) == 0 && len(c.UnknownExtKeyUsage) == 0 {
		return true
	}
	for _, u := range c.ExtKeyUsage {
		if u == x509.ExtKeyUsageCodeSigning || u == x509.ExtKeyUsageAny {
			return true
		}
	}
	return false
}

// Signable says whether the certificate and its key are ones Sign accepts: a key of a proven type, and a certificate that may
// sign code (not a TLS-only certificate, which makes mstsc call the file corrupt).
func Signable(c *x509.Certificate, key crypto.Signer) bool {
	if c == nil || key == nil {
		return false
	}
	if !canSignCode(c) {
		return false
	}
	switch pub := key.Public().(type) {
	case *ecdsa.PublicKey:
		return pub.Curve == elliptic.P256()
	case *rsa.PublicKey:
		return pub.N.BitLen() >= 2048
	}
	return false
}

// Sign returns the "signscope" value and the "signature" value for the settings, in the order given (the caller passes them in
// the order of Microsoft's list). chain is the signer's certificate first, then its intermediates.
func Sign(settings []Setting, chain []*x509.Certificate, key crypto.Signer) (scope, signature string, err error) {
	if len(chain) == 0 || !Signable(chain[0], key) {
		return "", "", ErrUnsupportedKey
	}
	if len(settings) == 0 {
		return "", "", errors.New("rdpsign: nothing to sign")
	}
	names := make([]string, len(settings))
	for i, s := range settings {
		if s.Name == "" || strings.ContainsAny(s.Name, ",\r\n\x00") || strings.ContainsAny(s.Line, "\r\n\x00") {
			return "", "", errors.New("rdpsign: a setting holds a line break or a comma in its name")
		}
		names[i] = s.Name
	}
	scope = strings.Join(names, ",")
	digest := sha256.Sum256(SignedText(settings, scope))
	raw, err := key.Sign(rand.Reader, digest[:], crypto.SHA256)
	if err != nil {
		return "", "", err
	}
	sigAlg := algID(oidRSA, true)
	if _, ok := key.Public().(*ecdsa.PublicKey); ok {
		sigAlg = algID(oidECDSASHA256, false)
	}
	cms := buildCMS(chain, raw, sigAlg)
	if len(cms) > 1<<24 {
		return "", "", errors.New("rdpsign: the certificate chain is too large")
	}
	head := make([]byte, 12, 12+len(cms))
	binary.LittleEndian.PutUint32(head, 0x00010001)
	binary.LittleEndian.PutUint32(head[4:], 1)
	binary.LittleEndian.PutUint32(head[8:], uint32(len(cms))) //nolint:gosec // a certificate chain is far below 4 GiB
	return scope, base64.StdEncoding.EncodeToString(append(head, cms...)), nil
}

// SignedText is the exact text the signature covers: the scoped lines, the scope line and a closing NUL, in UTF-16LE.
func SignedText(settings []Setting, scope string) []byte {
	var b strings.Builder
	for _, s := range settings {
		b.WriteString(s.Line + "\r\n")
	}
	b.WriteString("signscope:s:" + scope + "\r\n\x00")
	return UTF16LE(b.String())
}

// UTF16LE encodes s as UTF-16 little endian with no byte order mark.
func UTF16LE(s string) []byte {
	u := utf16.Encode([]rune(s))
	out := make([]byte, 2*len(u))
	for i, c := range u {
		binary.LittleEndian.PutUint16(out[2*i:], c)
	}
	return out
}

// DER is written out here so that nothing depends on a library's idea of SET ordering.

func tlv(tag byte, parts ...[]byte) []byte {
	n := 0
	for _, p := range parts {
		n += len(p)
	}
	out := []byte{tag}
	switch {
	case n < 0x80:
		out = append(out, byte(n))
	case n < 0x100:
		out = append(out, 0x81, byte(n))
	case n < 0x10000:
		out = append(out, 0x82, byte(n>>8), byte(n))
	default:
		out = append(out, 0x83, byte(n>>16), byte(n>>8), byte(n))
	}
	for _, p := range parts {
		out = append(out, p...)
	}
	return out
}

func oid(o asn1.ObjectIdentifier) []byte {
	b, _ := asn1.Marshal(o) //nolint:errcheck // an object identifier of small arcs cannot fail to marshal
	return b
}

// algID is an AlgorithmIdentifier; withNull adds the NULL parameters (SHA-256 and rsaEncryption have them, ecdsa-with-SHA256 has none).
func algID(o asn1.ObjectIdentifier, withNull bool) []byte {
	if withNull {
		return tlv(0x30, oid(o), []byte{0x05, 0x00})
	}
	return tlv(0x30, oid(o))
}

func integer(n *big.Int) []byte {
	b, _ := asn1.Marshal(n) //nolint:errcheck // a big integer always marshals
	return b
}

func buildCMS(chain []*x509.Certificate, sig, sigAlg []byte) []byte {
	leaf := chain[0]
	var certs [][]byte
	for i, c := range chain {
		if i > 0 && bytes.Equal(c.RawSubject, c.RawIssuer) {
			continue // a root is the receiver's to hold
		}
		certs = append(certs, c.Raw)
	}
	signerInfo := tlv(0x30,
		[]byte{0x02, 0x01, 0x01}, // version 1: the signer is named by issuer and serial number
		tlv(0x30, leaf.RawIssuer, integer(leaf.SerialNumber)),
		algID(oidSHA256, true),
		sigAlg,
		tlv(0x04, sig),
	)
	signedData := tlv(0x30,
		[]byte{0x02, 0x01, 0x01},
		tlv(0x31, algID(oidSHA256, true)),
		tlv(0x30, oid(oidData)), // detached: no content
		tlv(0xA0, certs...),
		tlv(0x31, signerInfo),
	)
	return tlv(0x30, oid(oidSignedData), tlv(0xA0, signedData))
}
