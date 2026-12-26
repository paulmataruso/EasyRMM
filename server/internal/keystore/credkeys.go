package keystore

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Rotating an organization's credential key, and the keystore's encrypted
// export and import of its credentials (ADR-0066 slice 7, ADR-0081). The
// secrets stay in the keystore: a rotation re-seals each record inside it, an
// export has it seal each under a key made from a passphrase, and an import
// has it open the file and seal each secret to the organization's key.

// Audit actions of the export and import. Neither carries a secret, a name or
// the passphrase.
const (
	ActionCredentialExport = "credential.export" //nolint:gosec // an audit action, not a credential
	ActionCredentialImport = "credential.import" //nolint:gosec // an audit action, not a credential
)

// Sizes of an export.
const (
	// MinExportPassphrase is the shortest passphrase an export takes.
	MinExportPassphrase = 12
	maxExportPassphrase = 256
	// batchBudget bounds the bytes of records in one call to the keystore, so
	// that a request and its answer stay inside the socket's message size.
	batchBudget = 24 << 10
	// MaxImportFile bounds an import's file.
	MaxImportFile = 24 << 20
)

// ExportFormat is the first field of a credential export file.
const ExportFormat = CredentialExportFormat

// ExportKDF says how the file's key is made from the passphrase.
type ExportKDF struct {
	Alg       string `json:"alg"`
	Salt      []byte `json:"salt"`
	MemoryKiB int    `json:"memoryKiB"`
	Passes    int    `json:"passes"`
	Lanes     int    `json:"lanes"`
}

// ExportRecord is one credential in the file: sealed, with its non-secret
// fields inside.
type ExportRecord struct {
	ID     string `json:"id"`
	Sealed []byte `json:"sealed"`
}

// ExportFile is the file an export makes. It holds no field in the clear but
// the organization, the time, the count and the record IDs.
type ExportFile struct {
	Format         string         `json:"format"`
	OrganizationID uuid.UUID      `json:"organizationId"`
	CreatedAt      time.Time      `json:"createdAt"`
	KDF            ExportKDF      `json:"kdf"`
	Count          int            `json:"count"`
	Records        []ExportRecord `json:"records"`
}

type exportMeta struct {
	Name     string           `json:"name"`
	Kind     string           `json:"kind"`
	Username string           `json:"username"`
	URL      string           `json:"url"`
	Notes    string           `json:"notes"`
	SiteID   *uuid.UUID       `json:"siteId,omitempty"`
	Links    []CredentialLink `json:"links,omitempty"`
}

// RotateCredentialKey makes a new credential key for an organization, retires
// the old one and has the keystore re-seal every credential to the new key
// inside itself. The old key is kept, wrapped, until every record has moved.
// It is a person's act: an organization manager, with a step-up, audited.
func (s *Service) RotateCredentialKey(ctx context.Context, c access.Caller, org uuid.UUID) error {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return err
	}
	if c.Principal == nil || s.stepUp == nil {
		return apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return err
	}
	if s.ks == nil {
		return unavailableErr(ErrUnavailable)
	}
	if err := s.ready(ctx); err != nil {
		return unavailableErr(err)
	}
	id := uuid.New()
	made, err := s.ks.CreateOrgKey(ctx, org.String(), id.String(), "credential")
	if err != nil {
		return unavailableErr(err)
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var oldID uuid.UUID
		var version int
		err := tx.QueryRow(ctx, `UPDATE keystore_org_keys SET state = 'retired', retired_at = now()
			WHERE organization_id = $1 AND purpose = 'credential' AND state = 'active' RETURNING id, version`, org).Scan(&oldID, &version)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.Conflict("no_credential_key", "This organization has no stored credentials yet: its key is made with the first.")
		}
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO keystore_org_keys (id, organization_id, purpose, version, public_key, wrapped_private, kek_version)
			VALUES ($1, $2, 'credential', $3, $4, $5, $6)`, id, org, version+1, made.PublicKey, made.WrappedPrivate, made.KEKVersion); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: ActionOrgKeyRotated, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(),
			Details: map[string]any{"purpose": "credential", "retiredKeyId": oldID.String(), "newKeyId": id.String(), "version": version + 1, "kekVersion": made.KEKVersion},
		})
	})
	if err != nil {
		return err
	}
	go func() {
		if _, err := s.ResealCredentials(context.WithoutCancel(ctx)); err != nil {
			s.warn("re-sealing credentials to a new key", err)
		}
	}()
	return nil
}

// ResealCredentials moves the credentials sealed to a retired credential key
// to the organization's active one. The keystore opens each under the old key,
// seals it to the new and opens that again under the new before it answers;
// each swap only succeeds on the record it read. A retired key that no record
// needs is marked drained, once; it is kept, since backups may hold keys
// wrapped by it. It returns how many records moved.
func (s *Service) ResealCredentials(ctx context.Context) (int, error) {
	if s.ks == nil {
		return 0, nil
	}
	if err := s.ready(ctx); err != nil {
		return 0, nil //nolint:nilerr // a keystore that is not ready is not a failure: the records wait
	}
	type move struct {
		cred, org      uuid.UUID
		enc, ct        []byte
		oldID, newID   uuid.UUID
		oldWrap, nWrap string
	}
	total := 0
	for ctx.Err() == nil {
		var todo []move
		if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			rows, err := tx.Query(ctx, `SELECT cs.credential_id, cs.organization_id, cs.enc, cs.ciphertext, o.id, o.wrapped_private, n.id, n.wrapped_private
				FROM credential_secrets cs
				JOIN keystore_org_keys o ON o.id = cs.key_id AND o.state = 'retired' AND o.purpose = 'credential'
				JOIN keystore_org_keys n ON n.organization_id = o.organization_id AND n.purpose = 'credential' AND n.state = 'active'
				ORDER BY cs.set_at, cs.credential_id LIMIT $1`, rotationBatch)
			if err != nil {
				return err
			}
			defer rows.Close()
			for rows.Next() {
				var m move
				if err := rows.Scan(&m.cred, &m.org, &m.enc, &m.ct, &m.oldID, &m.oldWrap, &m.newID, &m.nWrap); err != nil {
					return err
				}
				todo = append(todo, m)
			}
			return rows.Err()
		}); err != nil {
			return total, err
		}
		moved := 0
		for _, m := range todo {
			if ctx.Err() != nil {
				break
			}
			oldCtx := credentialContext(m.org, m.cred, m.oldID)
			newCtx := credentialContext(m.org, m.cred, m.newID)
			cctx, cancel := context.WithTimeout(ctx, 15*time.Second)
			enc, ct, err := s.ks.ResealCredential(cctx, uuid.NewString(), m.cred.String(), m.oldWrap, oldCtx, newCtx, m.nWrap, m.enc, m.ct)
			cancel()
			if err != nil {
				s.warn("re-sealing a credential", err)
				if errors.Is(err, ErrUnavailable) {
					return total, nil
				}
				continue
			}
			var did bool
			if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
				tag, err := tx.Exec(ctx, `UPDATE credential_secrets SET key_id = $2, enc = $3, ciphertext = $4
					WHERE credential_id = $1 AND key_id = $5 AND enc = $6`, m.cred, m.newID, enc, ct, m.oldID, m.enc)
				did = err == nil && tag.RowsAffected() == 1
				return err
			}); err != nil {
				s.warn("recording a re-sealed credential", err)
				continue
			}
			if did {
				moved++
			}
		}
		total += moved
		if moved == 0 || len(todo) < rotationBatch {
			break
		}
	}
	return total, s.drainRetired(ctx)
}

// exportBatches splits records so that no call carries more than the budget.
func exportBatches(recs []CredRecord, size func(CredRecord) int) [][]CredRecord {
	var out [][]CredRecord
	var cur []CredRecord
	n := 0
	for _, r := range recs {
		sz := size(r)
		if len(cur) > 0 && (n+sz > batchBudget || len(cur) >= 100) {
			out = append(out, cur)
			cur, n = nil, 0
		}
		cur = append(cur, r)
		n += sz
	}
	if len(cur) > 0 {
		out = append(out, cur)
	}
	return out
}

func checkPassphrase(p string) error {
	switch {
	case len(p) < MinExportPassphrase:
		return apperr.Invalid("passphrase", "Use a passphrase of at least 12 characters.")
	case len(p) > maxExportPassphrase:
		return apperr.Invalid("passphrase", "Use a passphrase of at most 256 characters.")
	}
	return nil
}

// ExportCredentials makes the encrypted export of an organization's
// credentials: every credential at the organization and its sites, sealed in
// the keystore under a key made from the passphrase. It needs the
// organization's manage right and a step-up, is recorded before it starts and
// again if it fails, and is counted against the keystore's own limits. The
// file is the only way a customer's credentials leave, never as CSV.
func (s *Service) ExportCredentials(ctx context.Context, c access.Caller, org uuid.UUID, passphrase string, request uuid.UUID) (*ExportFile, error) {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	if c.IsSystem() || c.Principal == nil || s.stepUp == nil {
		return nil, apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	if err := checkPassphrase(passphrase); err != nil {
		return nil, err
	}
	needs, err := s.twoPerson(ctx, org)
	if err != nil {
		return nil, err
	}
	if needs && request == uuid.Nil {
		return nil, apperr.Conflict("approval_required", "A second administrator has to approve this export first. Ask for approval.")
	}
	if s.ks == nil {
		return nil, apperr.Unavailable("keystore_unavailable", "The keystore cannot be reached.")
	}
	if err := s.ready(ctx); err != nil {
		return nil, unavailableErr(err)
	}
	keys := map[string]string{}
	var recs []CredRecord
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT c.id, c.site_id, c.name, c.kind, c.username, c.url, c.notes, s.key_id, k.wrapped_private, s.enc, s.ciphertext
			FROM credentials c JOIN credential_secrets s ON s.credential_id = c.id JOIN keystore_org_keys k ON k.id = s.key_id
			WHERE c.organization_id = $1 ORDER BY c.created_at, c.id`, org)
		if err != nil {
			return err
		}
		type held struct {
			meta exportMeta
			rec  CredRecord
		}
		var all []held
		for rows.Next() {
			var h held
			var id, keyID uuid.UUID
			var wrapped string
			if err := rows.Scan(&id, &h.meta.SiteID, &h.meta.Name, &h.meta.Kind, &h.meta.Username, &h.meta.URL, &h.meta.Notes, &keyID, &wrapped, &h.rec.Enc, &h.rec.Ciphertext); err != nil {
				rows.Close()
				return err
			}
			h.rec.ID, h.rec.KeyID = id.String(), keyID.String()
			keys[h.rec.KeyID] = wrapped
			all = append(all, h)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		links, err := tx.Query(ctx, `SELECT l.credential_id, CASE WHEN l.asset_id IS NOT NULL THEN 'asset' ELSE 'page' END, coalesce(l.asset_id, l.page_id)
			FROM credential_links l WHERE l.organization_id = $1`, org)
		if err != nil {
			return err
		}
		byCred := map[string][]CredentialLink{}
		for links.Next() {
			var cid uuid.UUID
			var l CredentialLink
			if err := links.Scan(&cid, &l.Kind, &l.ID); err != nil {
				links.Close()
				return err
			}
			byCred[cid.String()] = append(byCred[cid.String()], l)
		}
		links.Close()
		if err := links.Err(); err != nil {
			return err
		}
		for _, h := range all {
			h.meta.Links = byCred[h.rec.ID]
			b, err := json.Marshal(h.meta)
			if err != nil {
				return err
			}
			h.rec.Meta = b
			recs = append(recs, h.rec)
		}
		return nil
	}); err != nil {
		return nil, err
	}
	if len(recs) == 0 {
		return nil, apperr.Conflict("no_credentials", "This organization has no stored credentials to export.")
	}
	if len(keys) > 8 {
		return nil, apperr.Conflict("keys_pending", "Some credentials are still moving to a new key. Try again in a minute.")
	}
	rid := uuid.NewString()
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if needs {
			if err := s.useExportApproval(ctx, tx, c, org, request); err != nil {
				return err
			}
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionCredentialExport, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"requestId": rid, "count": len(recs)}})
	}); err != nil {
		return nil, err
	}
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return nil, err
	}
	pass := []byte(passphrase)
	defer clear(pass)
	file := &ExportFile{Format: ExportFormat, OrganizationID: org, CreatedAt: s.now().UTC(), Count: len(recs),
		KDF: ExportKDF{Alg: "argon2id", Salt: salt, MemoryKiB: 64 * 1024, Passes: 3, Lanes: 4}}
	fail := func(err error) (*ExportFile, error) {
		code, out := mapReadError(err)
		werr := s.audit.Record(context.WithoutCancel(ctx), audit.Event{Actor: c.Actor, Action: ActionCredentialExport, Outcome: audit.Failure, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"requestId": rid, "code": code}})
		s.warn("auditing a failed credential export", werr)
		return nil, out
	}
	for i, batch := range exportBatches(recs, func(r CredRecord) int { return len(r.Enc) + len(r.Ciphertext) + len(r.Meta) + 80 }) {
		cctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		sealed, err := s.ks.ExportCredentials(cctx, rid, org.String(), keys, pass, salt, i+1, batch)
		cancel()
		if err != nil {
			return fail(err)
		}
		for j, r := range sealed {
			if r.ID != batch[j].ID || len(r.Sealed) == 0 {
				return fail(fmt.Errorf("%w: unexpected answer", ErrUnavailable))
			}
			file.Records = append(file.Records, ExportRecord{ID: r.ID, Sealed: r.Sealed})
		}
	}
	return file, nil
}

// ImportResult says what an import did, or with checkOnly would do.
type ImportResult struct {
	// Valid says the passphrase opens every record of the file.
	Valid    bool `json:"valid"`
	Total    int  `json:"total"`
	Created  int  `json:"created"`
	Existing int  `json:"existing"`
	// CheckOnly is true when nothing was written.
	CheckOnly bool `json:"checkOnly"`
}

// ImportCredentials restores an export into an organization. The keystore
// opens every record of the file with the passphrase, so a wrong passphrase
// or a damaged file is found before anything is written; it seals each secret
// to the organization's credential key and the secret never leaves it. A
// credential already in the organization with the same ID is left as it is.
// With checkOnly nothing is written: the file is only proved to open. It is
// one transaction, recorded with the counts.
func (s *Service) ImportCredentials(ctx context.Context, c access.Caller, org uuid.UUID, file *ExportFile, passphrase string, checkOnly bool) (*ImportResult, error) {
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return nil, err
	}
	if c.IsSystem() || c.Principal == nil || s.stepUp == nil {
		return nil, apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	if err := checkPassphrase(passphrase); err != nil {
		return nil, err
	}
	if file == nil || file.Format != ExportFormat || len(file.Records) == 0 || len(file.Records) != file.Count || len(file.KDF.Salt) != 16 ||
		file.KDF.Alg != "argon2id" || file.KDF.MemoryKiB != 64*1024 || file.KDF.Passes != 3 || file.KDF.Lanes != 4 {
		return nil, apperr.Invalid("file", "This is not a credential export made by EasyRMM.")
	}
	seen := map[string]bool{}
	for _, r := range file.Records {
		if _, err := uuid.Parse(r.ID); err != nil || seen[r.ID] || len(r.Sealed) == 0 {
			return nil, apperr.Invalid("file", "This is not a credential export made by EasyRMM.")
		}
		seen[r.ID] = true
	}
	if len(file.Records) > MaxCredentialsAtLevel*50 {
		return nil, apperr.Invalid("file", "The file holds too many credentials.")
	}
	var key *CredentialKey
	var err error
	if key, err = s.OrgCredentialKey(ctx, org); err != nil {
		return nil, err
	}
	// A credential of the file already here keeps what it has; one whose ID
	// another organization holds comes in under a new ID.
	existing, elsewhere := map[string]bool{}, map[string]bool{}
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, organization_id FROM credentials WHERE id = ANY ($1)`, recordIDs(file.Records))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id, o uuid.UUID
			if err := rows.Scan(&id, &o); err != nil {
				return err
			}
			if o == org {
				existing[id.String()] = true
			} else {
				elsewhere[id.String()] = true
			}
		}
		return rows.Err()
	}); err != nil {
		return nil, err
	}
	rid := uuid.NewString()
	pass := []byte(passphrase)
	defer clear(pass)
	in := make([]CredRecord, len(file.Records))
	for i, r := range file.Records {
		in[i] = CredRecord{ID: r.ID, Sealed: r.Sealed}
		if elsewhere[r.ID] {
			in[i].NewID = uuid.NewString()
		}
	}
	var opened []CredRecord
	for _, batch := range exportBatches(in, func(r CredRecord) int { return len(r.Sealed) + 1400 }) {
		cctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		got, err := s.ks.ImportCredentials(cctx, rid, org.String(), file.OrganizationID.String(), key.ID.String(), key.wrapped, pass, file.KDF.Salt, batch)
		cancel()
		if err != nil {
			var re *RemoteError
			if errors.As(err, &re) && re.Code == CodeRefused {
				return nil, apperr.Invalid("passphrase", "The passphrase is wrong or the file is damaged.")
			}
			_, out := mapReadError(err)
			return nil, out
		}
		if len(got) != len(batch) {
			return nil, unavailableErr(ErrUnavailable)
		}
		opened = append(opened, got...)
	}
	// A level holds one Active Directory account: the one already set there
	// stays, and the file's is counted as already here.
	if err := s.keepADAccounts(ctx, org, opened, existing); err != nil {
		return nil, err
	}
	res := &ImportResult{Valid: true, Total: len(opened), CheckOnly: checkOnly}
	for _, r := range opened {
		if existing[r.ID] {
			res.Existing++
		} else {
			res.Created++
		}
	}
	if checkOnly {
		return res, nil
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		sites, err := orgSiteIDs(ctx, tx, org)
		if err != nil {
			return err
		}
		for _, r := range opened {
			if existing[r.ID] {
				continue
			}
			var m exportMeta
			if err := json.Unmarshal(r.Meta, &m); err != nil {
				return apperr.Invalid("file", "The file is damaged.")
			}
			cid := uuid.MustParse(r.ID)
			if r.NewID != "" {
				cid = uuid.MustParse(r.NewID)
			}
			if err := checkCredential(&m.Name, &m.Kind, &m.Username, &m.URL, &m.Notes); err != nil {
				return apperr.Invalid("file", "The file holds a credential that cannot be restored.")
			}
			// The keystore allows the largest key; a secret of another kind
			// is held to its own limit (the sealed size gives the size).
			if len(r.Ciphertext) > MaxSecretFor(m.Kind)+16 {
				return apperr.Invalid("file", "The file holds a credential that cannot be restored.")
			}
			var site *uuid.UUID
			if m.SiteID != nil && sites[*m.SiteID] {
				site = m.SiteID
			}
			if _, err := tx.Exec(ctx, `INSERT INTO credentials (id, organization_id, site_id, name, kind, username, url, notes, created_by, updated_by, secret_set_at)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $9, now())`, cid, org, site, m.Name, m.Kind, m.Username, m.URL, m.Notes, c.Actor.Label); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO credential_secrets (credential_id, organization_id, key_id, enc, ciphertext) VALUES ($1, $2, $3, $4, $5)`,
				cid, org, key.ID, r.Enc, r.Ciphertext); err != nil {
				return err
			}
			x := &Credential{ID: cid, OrganizationID: org, SiteID: site}
			// Links that point at something that is gone are dropped.
			for _, l := range m.Links {
				q := `INSERT INTO credential_links (credential_id, organization_id, asset_id) SELECT $1, $2, a.id FROM assets a WHERE a.id = $3 AND a.organization_id = $2`
				if l.Kind == "page" {
					q = `INSERT INTO credential_links (credential_id, organization_id, page_id) SELECT $1, $2, p.id FROM doc_pages p WHERE p.id = $3 AND p.organization_id = $2 AND p.deleted_at IS NULL`
				} else if l.Kind != "asset" {
					continue
				}
				if _, err := tx.Exec(ctx, q+` ON CONFLICT DO NOTHING`, cid, org, l.ID); err != nil {
					return err
				}
			}
			if err := writeCredentialTerms(ctx, tx, x, m.Name); err != nil {
				return err
			}
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionCredentialImport, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(),
			Details: map[string]any{"requestId": rid, "total": res.Total, "created": res.Created, "existing": res.Existing, "sourceOrganization": file.OrganizationID.String()}})
	})
	if err != nil {
		return nil, err
	}
	return res, nil
}

func recordIDs(recs []ExportRecord) []uuid.UUID {
	out := make([]uuid.UUID, len(recs))
	for i, r := range recs {
		out[i] = uuid.MustParse(r.ID)
	}
	return out
}

func orgSiteIDs(ctx context.Context, tx pgx.Tx, org uuid.UUID) (map[uuid.UUID]bool, error) {
	rows, err := tx.Query(ctx, `SELECT id FROM sites WHERE organization_id = $1`, org)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[uuid.UUID]bool{}
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out[id] = true
	}
	return out, rows.Err()
}

// keepADAccounts marks as already here each Active Directory account of an
// export whose level (its site, or the organization when the site is gone)
// already has one, or gets one from an earlier record of the same file.
func (s *Service) keepADAccounts(ctx context.Context, org uuid.UUID, recs []CredRecord, existing map[string]bool) error {
	return s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		sites, err := orgSiteIDs(ctx, tx, org)
		if err != nil {
			return err
		}
		taken := map[uuid.UUID]bool{} // by site; the nil ID is the organization
		rows, err := tx.Query(ctx, `SELECT coalesce(site_id, $3) FROM credentials WHERE organization_id = $1 AND kind = $2`, org, KindADAccount, uuid.Nil)
		if err != nil {
			return err
		}
		have, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
		if err != nil {
			return err
		}
		for _, id := range have {
			taken[id] = true
		}
		for _, r := range recs {
			var m exportMeta
			if existing[r.ID] || json.Unmarshal(r.Meta, &m) != nil || m.Kind != KindADAccount {
				continue // a record that does not parse is refused where it is restored
			}
			level := uuid.Nil
			if m.SiteID != nil && sites[*m.SiteID] {
				level = *m.SiteID
			}
			if taken[level] {
				existing[r.ID] = true
			}
			taken[level] = true
		}
		return nil
	})
}
