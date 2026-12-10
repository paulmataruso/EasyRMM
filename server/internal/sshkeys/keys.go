package sshkeys

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"encoding/pem"
	"errors"
	"strings"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The key types the library makes.
const (
	TypeEd25519 = "ed25519"
	TypeECDSA   = "ecdsa"
	TypeRSA     = "rsa"
)

// minRSAImport is the smallest RSA key the library accepts.
const minRSAImport = 2048

// maxPrivateText is the largest private key text accepted.
const maxPrivateText = 8192

// material is a key pair as the library holds it for a moment: the private
// key in OpenSSH text (nil for a public-only key) and what is stored in the
// open. The caller wipes private.
type material struct {
	private     []byte
	keyType     string
	bits        int
	fingerprint string
	public      string // "type base64"
}

// generate makes a key pair. Defaults: Ed25519; ECDSA 256; RSA 3072.
func generate(keyType string, bits int, comment string) (*material, error) {
	var priv any
	switch keyType {
	case "", TypeEd25519:
		_, k, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			return nil, err
		}
		priv = k
	case TypeECDSA:
		var curve elliptic.Curve
		switch bits {
		case 0, 256:
			curve = elliptic.P256()
		case 384:
			curve = elliptic.P384()
		case 521:
			curve = elliptic.P521()
		default:
			return nil, apperr.Invalid("bits", "An ECDSA key is 256, 384 or 521 bits.")
		}
		k, err := ecdsa.GenerateKey(curve, rand.Reader)
		if err != nil {
			return nil, err
		}
		priv = k
	case TypeRSA:
		switch bits {
		case 0:
			bits = 3072
		case 3072, 4096:
		default:
			return nil, apperr.Invalid("bits", "An RSA key is 3072 or 4096 bits.")
		}
		k, err := rsa.GenerateKey(rand.Reader, bits)
		if err != nil {
			return nil, err
		}
		priv = k
	default:
		return nil, apperr.Invalid("type", "Use ed25519, ecdsa or rsa.")
	}
	return fromPrivate(priv, comment)
}

// fromPrivate writes the private key as OpenSSH text and works out the
// public side.
func fromPrivate(priv any, comment string) (*material, error) {
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		return nil, err
	}
	block, err := ssh.MarshalPrivateKey(priv, comment)
	if err != nil {
		return nil, err
	}
	m := describe(signer.PublicKey())
	m.private = pem.EncodeToMemory(block)
	return m, nil
}

// describe reads what is stored in the open from a public key.
func describe(pub ssh.PublicKey) *material {
	m := &material{fingerprint: ssh.FingerprintSHA256(pub)}
	m.public = strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub)))
	switch pub.Type() {
	case ssh.KeyAlgoED25519:
		m.keyType, m.bits = TypeEd25519, 256
	case ssh.KeyAlgoECDSA256:
		m.keyType, m.bits = TypeECDSA, 256
	case ssh.KeyAlgoECDSA384:
		m.keyType, m.bits = TypeECDSA, 384
	case ssh.KeyAlgoECDSA521:
		m.keyType, m.bits = TypeECDSA, 521
	case ssh.KeyAlgoRSA:
		m.keyType = TypeRSA
		if cp, ok := pub.(ssh.CryptoPublicKey); ok {
			if rk, ok := cp.CryptoPublicKey().(*rsa.PublicKey); ok {
				m.bits = rk.N.BitLen()
			}
		}
	}
	return m
}

// parsePrivate reads a private key given as text and writes it back as
// OpenSSH text, so that every stored key is in one form. A key protected by
// a passphrase is refused: the keystore holds the key, and a passphrase
// would have to be kept as well.
func parsePrivate(text, comment string) (*material, error) {
	if len(text) > maxPrivateText {
		return nil, apperr.Invalid("privateKey", "A private key is at most 8,192 characters.")
	}
	b := []byte(text)
	defer clear(b)
	raw, err := ssh.ParseRawPrivateKey(b)
	if err != nil {
		var pm *ssh.PassphraseMissingError
		if errors.As(err, &pm) {
			return nil, apperr.Invalid("privateKey", "This key is protected by a passphrase. Remove the passphrase first, then add it.")
		}
		return nil, apperr.Invalid("privateKey", "This is not a private key in a form that can be read (OpenSSH, PEM or PKCS#8).")
	}
	if p, ok := raw.(*ed25519.PrivateKey); ok {
		raw = *p
	}
	switch raw.(type) {
	case ed25519.PrivateKey, *ecdsa.PrivateKey, *rsa.PrivateKey:
	default:
		return nil, apperr.Invalid("privateKey", "Only Ed25519, ECDSA and RSA keys are kept.")
	}
	m, err := fromPrivate(raw, comment)
	if err != nil {
		return nil, apperr.Invalid("privateKey", "This key cannot be used.")
	}
	if m.keyType == TypeRSA && m.bits < minRSAImport {
		clear(m.private)
		return nil, apperr.Invalid("privateKey", "An RSA key must be at least 2048 bits.")
	}
	return m, nil
}

// parsePublic reads one public key line. Options and certificates are
// refused: a library entry is a plain key.
func parsePublic(text string) (m *material, comment string, err error) {
	text = strings.TrimSpace(text)
	if text == "" || len(text) > 4096 || strings.ContainsAny(text, "\r\n") {
		return nil, "", apperr.Invalid("publicKey", "Give one public key line.")
	}
	pub, c, opts, _, perr := ssh.ParseAuthorizedKey([]byte(text))
	if perr != nil || len(opts) > 0 {
		return nil, "", apperr.Invalid("publicKey", "This is not a plain public key line (type, key, optional comment).")
	}
	if _, isCert := pub.(*ssh.Certificate); isCert {
		return nil, "", apperr.Invalid("publicKey", "A certificate is not a public key.")
	}
	m = describe(pub)
	if m.keyType == "" {
		return nil, "", apperr.Invalid("publicKey", "Only Ed25519, ECDSA and RSA keys are kept.")
	}
	if m.keyType == TypeRSA && m.bits < minRSAImport {
		return nil, "", apperr.Invalid("publicKey", "An RSA key must be at least 2048 bits.")
	}
	return m, c, nil
}

// filename is the name a downloaded key gets.
func filename(keyType string) string {
	switch keyType {
	case TypeECDSA:
		return "id_ecdsa"
	case TypeRSA:
		return "id_rsa"
	}
	return "id_ed25519"
}
