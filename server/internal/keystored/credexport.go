package keystored

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"strconv"

	"golang.org/x/crypto/argon2"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// Credential key rotation, and the encrypted export and import of an
// organization's credentials (ADR-0066 slice 7, ADR-0081). Plaintext secrets
// stay inside this process: the re-seal and the import return ciphertext, and
// the export returns each record sealed under a key made from a passphrase.

// ExportLimits cap the records the export opens, counted per record: it
// opens secrets, so a caller that holds the server process gets no more of
// them through it than a person reading by hand could.
var ExportLimits = Limits{OrgHour: 2000, OrgDay: 4000, TotalHour: 4000}

// Export file's key derivation: Argon2id, the keystore's own parameters.
const (
	minExportPassphrase = 12
	maxExportPassphrase = 256
	exportSaltSize      = 16
	maxBatchRecords     = 200
	maxMeta             = 8 << 10
)

func exportAAD(format, org, id string) []byte {
	return []byte(format + "|" + org + "|" + id)
}

func credCtx(org, id, keyID string) escrowcrypto.Context {
	return escrowcrypto.Context{Org: org, Device: "credential", Volume: id, Protector: "secret", OrgKey: keyID}
}

// ResealCredentialRequest is one credential record to move from an
// organization's old credential key to its new one.
type ResealCredentialRequest struct {
	RequestID, Record string
	OldWrapped        string
	Old, New          escrowcrypto.Context
	NewWrapped        string
	Enc, Ciphertext   []byte
}

// ResealCredential opens a record under the organization's old credential key
// and seals it to the new one. Both contexts agree in everything but the key's
// ID. The recipient is derived here from the new key's wrapped private half,
// so a caller cannot choose who the record is sealed to; the result is opened
// again under the new key and compared before it is returned.
func (k *Keystore) ResealCredential(r ResealCredentialRequest) (enc, ct []byte, err error) {
	o, n := r.Old, r.New
	if !o.Valid() || !n.Valid() || r.NewWrapped == "" || o.Org != n.Org || o.Device != n.Device || o.Volume != n.Volume ||
		o.Protector != n.Protector || o.OrgKey == n.OrgKey || len(r.RequestID) > 128 || len(r.Record) > 128 {
		return nil, nil, fail(keystore.CodeBadRequest, "the re-seal request is not valid")
	}
	ver, sealed, err := parseWrapped(r.OldWrapped)
	if err != nil {
		return nil, nil, fail(keystore.CodeBadRequest, "the wrapped key is not in a known format")
	}
	nver, nsealed, err := parseWrapped(r.NewWrapped)
	if err != nil {
		return nil, nil, fail(keystore.CodeBadRequest, "the new wrapped key is not in a known format")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	kek, err := k.kekFor(ver)
	if err != nil {
		return nil, nil, err
	}
	priv, err := unwrap(kek, sealed, wrapAAD(o.Org, o.OrgKey, "credential"))
	if err != nil {
		return nil, nil, fail(keystore.CodeBadRequest, "the wrapped key does not open for this organization")
	}
	defer zero(priv)
	pt, err := escrowcrypto.OpenRaw(priv, o.Info(), r.Enc, r.Ciphertext)
	if err != nil {
		return nil, nil, fail(keystore.CodeRefused, "the record does not open")
	}
	defer zero(pt)
	nkek, err := k.kekFor(nver)
	if err != nil {
		return nil, nil, err
	}
	npriv, err := unwrap(nkek, nsealed, wrapAAD(n.Org, n.OrgKey, "credential"))
	if err != nil {
		return nil, nil, fail(keystore.CodeRefused, "the new key does not open for this organization")
	}
	defer zero(npriv)
	npub, err := escrowcrypto.PublicFrom(npriv)
	if err != nil {
		return nil, nil, fail(keystore.CodeRefused, "the new key is not a credential key")
	}
	enc, ct, err = escrowcrypto.SealRaw(npub, n.Info(), pt)
	if err != nil {
		return nil, nil, err
	}
	back, err := escrowcrypto.OpenRaw(npriv, n.Info(), enc, ct)
	same := err == nil && subtle.ConstantTimeCompare(back, pt) == 1
	zero(back)
	if !same {
		return nil, nil, fail(keystore.CodeInternal, "the re-sealed record does not open under the new key")
	}
	if _, err := k.log.append(keystore.LogEntry{Op: keystore.OpResealCredential, Org: o.Org,
		Record: r.Record + " key " + o.OrgKey + " v" + strconv.Itoa(ver) + " > " + n.OrgKey + " v" + strconv.Itoa(nver), RequestID: r.RequestID, Result: "ok"}); err != nil {
		return nil, nil, fail(keystore.CodeLogBroken, "the keystore cannot write its log, so it re-seals nothing")
	}
	return enc, ct, nil
}

func exportKey(passphrase, salt []byte) ([]byte, *Error) {
	if len(passphrase) < minExportPassphrase || len(passphrase) > maxExportPassphrase {
		return nil, fail(keystore.CodeBadRequest, "the export passphrase must be 12 to 256 bytes")
	}
	if len(salt) != exportSaltSize {
		return nil, fail(keystore.CodeBadRequest, "the export salt is not valid")
	}
	return argon2.IDKey(passphrase, salt, argonPasses, argonMemory, argonLanes, argonKeySize), nil
}

func gcm(key []byte) (cipher.AEAD, error) {
	b, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(b)
}

// frame is a record's plaintext: the length of the meta, the meta, the secret.
func frame(meta, secret []byte) []byte {
	b := make([]byte, 4, 4+len(meta)+len(secret))
	binary.BigEndian.PutUint32(b, uint32(len(meta))) //nolint:gosec // the metadata is a few hundred bytes
	b = append(b, meta...)
	return append(b, secret...)
}

func unframe(b []byte) (meta, secret []byte, ok bool) {
	if len(b) < 4 {
		return nil, nil, false
	}
	n := int(binary.BigEndian.Uint32(b))
	if n > maxMeta || len(b) < 4+n {
		return nil, nil, false
	}
	return b[4 : 4+n], b[4+n:], true
}

// ExportRequest is one batch of an export.
type ExportRequest struct {
	RequestID string
	Org       string
	// Keys maps the credential keys' IDs to their wrapped private halves.
	Keys       map[string]string
	Passphrase []byte
	Salt       []byte
	Batch      int
	Records    []keystore.CredRecord
}

// ExportCredentials opens each record under the organization's credential key
// it is sealed to and returns it sealed again under a key made from the
// passphrase, with its meta inside, bound to the organization and the record.
// Each is opened again before the batch is returned, so a file that cannot be
// read back is never handed out. The records are counted one by one against
// the export's limits, and one log line says how many left under which
// request.
func (k *Keystore) ExportCredentials(r ExportRequest) ([]keystore.CredRecord, error) {
	if r.Org == "" || len(r.Org) > 128 || r.RequestID == "" || len(r.RequestID) > 128 || len(r.Records) == 0 || len(r.Records) > maxBatchRecords || len(r.Keys) == 0 || len(r.Keys) > 8 {
		return nil, fail(keystore.CodeBadRequest, "the export request is not valid")
	}
	key, e := exportKey(r.Passphrase, r.Salt)
	if e != nil {
		return nil, e
	}
	defer zero(key)
	aead, err := gcm(key)
	if err != nil {
		return nil, err
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	now := k.opts.Now()
	if e := k.exports.checkN(r.Org, now, len(r.Records)); e != nil {
		k.note(keystore.LogEntry{Op: keystore.OpExportCredentials, Org: r.Org, RequestID: r.RequestID, Result: e.Code})
		return nil, e
	}
	privs := map[string][]byte{}
	defer func() {
		for _, p := range privs {
			zero(p)
		}
	}()
	out := make([]keystore.CredRecord, 0, len(r.Records))
	for _, rec := range r.Records {
		if rec.ID == "" || len(rec.ID) > 128 || len(rec.Meta) > maxMeta {
			return nil, fail(keystore.CodeBadRequest, "the export request is not valid")
		}
		priv, ok := privs[rec.KeyID]
		if !ok {
			wrapped, found := r.Keys[rec.KeyID]
			if !found {
				return nil, fail(keystore.CodeBadRequest, "a record names a key that was not sent")
			}
			ver, sealed, err := parseWrapped(wrapped)
			if err != nil {
				return nil, fail(keystore.CodeBadRequest, "the wrapped key is not in a known format")
			}
			kek, err := k.kekFor(ver)
			if err != nil {
				return nil, err
			}
			if priv, err = unwrap(kek, sealed, wrapAAD(r.Org, rec.KeyID, "credential")); err != nil {
				return nil, fail(keystore.CodeBadRequest, "the wrapped key does not open for this organization")
			}
			privs[rec.KeyID] = priv
		}
		secret, err := escrowcrypto.OpenRaw(priv, credCtx(r.Org, rec.ID, rec.KeyID).Info(), rec.Enc, rec.Ciphertext)
		if err != nil {
			return nil, fail(keystore.CodeRefused, "record %s does not open", rec.ID)
		}
		plain := frame(rec.Meta, secret)
		zero(secret)
		nonce := make([]byte, aead.NonceSize(), aead.NonceSize()+len(plain)+aead.Overhead())
		if _, err := rand.Read(nonce); err != nil {
			zero(plain)
			return nil, err
		}
		aad := exportAAD(keystore.CredentialExportFormat, r.Org, rec.ID)
		sealed := aead.Seal(nonce, nonce, plain, aad)
		back, err := aead.Open(nil, sealed[:aead.NonceSize()], sealed[aead.NonceSize():], aad)
		same := err == nil && bytes.Equal(back, plain)
		zero(back)
		zero(plain)
		if !same {
			return nil, fail(keystore.CodeInternal, "an exported record does not open again")
		}
		out = append(out, keystore.CredRecord{ID: rec.ID, Sealed: sealed})
	}
	if _, err := k.log.append(keystore.LogEntry{Op: keystore.OpExportCredentials, Org: r.Org, Record: "n=" + strconv.Itoa(len(out)) + " batch=" + strconv.Itoa(r.Batch),
		RequestID: r.RequestID, Result: "ok", Plaintext: true}); err != nil {
		return nil, fail(keystore.CodeLogBroken, "the keystore cannot write its log, so it exports nothing")
	}
	k.exports.addN(r.Org, now, len(out))
	return out, nil
}

// ImportRequest is one batch of an import.
type ImportRequest struct {
	RequestID string
	// Org is the organization the credentials go to; SourceOrg is the one the
	// file was made for.
	Org, SourceOrg string
	// KeyID and Wrapped are the target organization's active credential key.
	KeyID, Wrapped string
	Passphrase     []byte
	Salt           []byte
	Records        []keystore.CredRecord
}

// ImportCredentials opens a batch of an export's records with the passphrase
// and seals each secret to the target organization's credential key. The
// secret does not come back: the answer holds the record's meta, in the clear
// since the server keeps those fields, and the new seal. A wrong passphrase, a
// damaged record or one made for another organization or record is refused.
func (k *Keystore) ImportCredentials(r ImportRequest) ([]keystore.CredRecord, error) {
	if r.Org == "" || r.SourceOrg == "" || len(r.Org) > 128 || len(r.SourceOrg) > 128 || r.KeyID == "" || len(r.KeyID) > 128 ||
		r.RequestID == "" || len(r.RequestID) > 128 || len(r.Records) == 0 || len(r.Records) > maxBatchRecords {
		return nil, fail(keystore.CodeBadRequest, "the import request is not valid")
	}
	key, e := exportKey(r.Passphrase, r.Salt)
	if e != nil {
		return nil, e
	}
	defer zero(key)
	aead, err := gcm(key)
	if err != nil {
		return nil, err
	}
	ver, sealed, err := parseWrapped(r.Wrapped)
	if err != nil {
		return nil, fail(keystore.CodeBadRequest, "the wrapped key is not in a known format")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	kek, err := k.kekFor(ver)
	if err != nil {
		return nil, err
	}
	priv, err := unwrap(kek, sealed, wrapAAD(r.Org, r.KeyID, "credential"))
	if err != nil {
		return nil, fail(keystore.CodeBadRequest, "the wrapped key does not open for this organization")
	}
	defer zero(priv)
	pub, err := escrowcrypto.PublicFrom(priv)
	if err != nil {
		return nil, fail(keystore.CodeRefused, "the key is not a credential key")
	}
	out := make([]keystore.CredRecord, 0, len(r.Records))
	for _, rec := range r.Records {
		if rec.ID == "" || len(rec.ID) > 128 || len(rec.Sealed) <= aead.NonceSize()+aead.Overhead() {
			return nil, fail(keystore.CodeBadRequest, "the import request is not valid")
		}
		n := aead.NonceSize()
		plain, err := aead.Open(nil, rec.Sealed[:n], rec.Sealed[n:], exportAAD(keystore.CredentialExportFormat, r.SourceOrg, rec.ID))
		if err != nil {
			return nil, fail(keystore.CodeRefused, "the passphrase is wrong or the file is damaged")
		}
		meta, secret, ok := unframe(plain)
		if !ok || len(secret) == 0 || len(secret) > keystore.MaxKeySecretBytes {
			zero(plain)
			return nil, fail(keystore.CodeRefused, "the file is damaged")
		}
		target := rec.ID
		if rec.NewID != "" {
			target = rec.NewID
		}
		if len(target) > 128 {
			zero(plain)
			return nil, fail(keystore.CodeBadRequest, "the import request is not valid")
		}
		enc, ct, err := escrowcrypto.SealRaw(pub, credCtx(r.Org, target, r.KeyID).Info(), secret)
		metaOut := bytes.Clone(meta)
		zero(plain)
		if err != nil {
			return nil, err
		}
		out = append(out, keystore.CredRecord{ID: rec.ID, NewID: rec.NewID, Enc: enc, Ciphertext: ct, Meta: metaOut})
	}
	if _, err := k.log.append(keystore.LogEntry{Op: keystore.OpImportCredentials, Org: r.Org, Record: "n=" + strconv.Itoa(len(out)) + " from " + r.SourceOrg,
		RequestID: r.RequestID, Result: "ok"}); err != nil {
		return nil, fail(keystore.CodeLogBroken, "the keystore cannot write its log, so it imports nothing")
	}
	return out, nil
}
