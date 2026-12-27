package hyperv

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
)

// The guardian copy (ADR-0115 section 8.5; W3-6b): the fallback when the per-VM grant cannot be used (the VM cannot be turned off, or it is a
// cluster role). Three requests make one copy, all tier 3 with hyperv.trust, under one typed name (the source host's) and one step-up:
//
//   - guardian_receive on B, the host that gets the guardian: an operation (kind guardian_receive) whose first step makes a one-time key in
//     B's machine key store, not exportable, and whose await step waits for the guardian. Its record names A as its peer (both hosts see
//     it in Tasks and in the audit) and keeps, in its detail, what the copy is of (the guardian's thumbprints, bind) and the name B gives it.
//   - guardian_send on A: no operation. The server accepts it only for a receive that waits for it (read in the last two minutes, at its
//     await step), and injects the one-time key's public half from the receive's journal. The result is the envelope, which only that
//     key opens. It is withheld: never served, never audited (its length and SHA-256 are), and dropped when the import used it, when the
//     receive ended, or after ten minutes (expireEnvelopes).
//   - guardian_import, a control of B's receive: the server copies A's newest envelope for this receive into the import's job as a secret
//     (sealed apart, placed in the job at delivery only). B opens it, adds the guardian, deletes the one-time key; the receive then ends.
//
// A private key is never in the clear anywhere but in A's and B's process memory: the envelope is AES-256-CBC with HMAC-SHA-256 (encrypt,
// then MAC) under keys wrapped with RSA-OAEP-SHA-256 to B's one-time key, which cannot be exported from B. Cancel the copy is op_pair_end
// of the receive, which a person may send at any time before the import (there is no send record); it deletes the one-time key.

const (
	// CodeGuardianNotExportable: A does not hold the guardian's keys in a form it can export (a copied guardian never is).
	CodeGuardianNotExportable = "guardian_not_exportable"
	// CodeGuardianHere: B holds the guardian's keys already (the host refuses the same code).
	CodeGuardianHere = "guardian_here"
	// CodeGuardianCopyOpen: another copy of the same guardian to the same host is still open (the host refuses the same code).
	CodeGuardianCopyOpen = "guardian_copy_open"
	// CodeEnvelopeMissing: there is no envelope from A for this receive, made in the last ten minutes.
	CodeEnvelopeMissing = "envelope_missing"
	// codeCopyNotWaiting: the import's record is not a receive that waits now (the host refuses the same code).
	codeCopyNotWaiting = "copy_not_waiting"
)

// receiveKey is the public half of a receive's one-time key as its journal lists it (an output of kind key): RSA 3072, its key ID the
// SHA-256 of the modulus.
type receiveKey struct {
	Modulus  string `json:"modulus"`
	Exponent string `json:"exponent"`
	KeyID    string `json:"keyId"`
}

// receiveKeyOf finds a waiting receive's one-time key in its journal's outputs: nil when there is none, it is gone, or it is not what the
// receive makes (the host checks the same again before it encrypts anything to it).
func receiveKeyOf(outputs json.RawMessage) *receiveKey {
	var outs []struct {
		Kind      string      `json:"kind"`
		State     string      `json:"state"`
		PublicKey *receiveKey `json:"publicKey"`
	}
	if json.Unmarshal(outputs, &outs) != nil {
		return nil
	}
	for _, o := range outs {
		if o.Kind != "key" || o.State != "exists" || o.PublicKey == nil {
			continue
		}
		m, err := base64.StdEncoding.DecodeString(o.PublicKey.Modulus)
		if err != nil || len(m) != 384 || m[0]&0x80 == 0 {
			return nil
		}
		x, err := base64.StdEncoding.DecodeString(o.PublicKey.Exponent)
		if err != nil || len(x) < 1 || len(x) > 4 {
			return nil
		}
		sum := sha256.Sum256(m)
		if hex.EncodeToString(sum[:]) != strings.ToLower(o.PublicKey.KeyID) {
			return nil
		}
		k := *o.PublicKey
		k.KeyID = strings.ToLower(k.KeyID)
		return &k
	}
	return nil
}

// thumbs are a request's guardian thumbprints, upper case as the reads print them.
func thumbs(params map[string]any) (string, string) {
	return strings.ToUpper(str(params, "signingThumbprint")), strings.ToUpper(str(params, "encryptionThumbprint"))
}

// findGuardian is the guardian with both thumbprints in a host's guardian read, or nil.
func findGuardian(hg *guardian.HostGuardians, sign, enc string) *guardian.HostGuardian {
	want := guardian.Guardian{SigningThumbprint: sign, EncryptionThumbprint: enc}
	for i := range hg.Guardians {
		if sameGuardian(want, hg.Guardians[i].Guardian) {
			return &hg.Guardians[i]
		}
	}
	return nil
}

// requireExportable: the source's fresh guardian read shows the guardian with both private keys there, exportable (a host's own local
// guardian; a guardian a copy added never is, so a copy is never passed on).
func requireExportable(src *guardian.HostGuardians, sign, enc string) error {
	g := findGuardian(src, sign, enc)
	if g == nil {
		return apperr.Conflict(CodeGuardianMismatch, "The other host's guardian read does not list that guardian. Read the host again, and choose one of its guardians.")
	}
	if !g.Local || !g.SigningKeyHere || !g.EncryptionKeyHere || g.Exportable == nil || !*g.Exportable {
		return apperr.Conflict(CodeGuardianNotExportable, "The host does not hold that guardian's private keys in a form it can export (a copied guardian never is), so the guardian cannot be copied from there. Nothing was started.")
	}
	return nil
}

// requireSourceName: the typed subject is the source host's name.
func requireSourceName(params map[string]any, name string) error {
	if !strings.EqualFold(strings.TrimSpace(str(params, "sourceName")), name) {
		return apperr.Invalid("params.sourceName", "Type the name of the host the guardian comes from.")
	}
	return nil
}

// checkGuardianReceive is the preflight of guardian_receive on B: both hosts locked; A in the organization with hyperv.trust at its site,
// answering, and its fresh guardian read showing the guardian exportable there; B's fresh read showing the client and not the keys; no other
// copy of the guardian to B open; then the operation preflight. The record names A as its peer.
func (s *Service) checkGuardianReceive(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	dev := req.Device
	opID, err := uuid.Parse(str(req.Params, "opId"))
	if err != nil {
		return winmod.OperationCheck{}, apperr.Invalid("params.opId", "Send the operation's ID.")
	}
	pairID, err := uuid.Parse(str(req.Params, winmod.ParamPairOpID))
	if err != nil || pairID == opID {
		return winmod.OperationCheck{}, apperr.Invalid("params.pairOpId", "Send the ID of the copy's other half.")
	}
	peer, err := uuid.Parse(str(req.Params, winmod.ParamPeerDeviceID))
	if err != nil || peer == dev.ID {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "Name the other Hyper-V host, which holds the guardian.")
	}
	if err := lockHostPair(ctx, tx, dev.ID, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, peer)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	if err := requireSourceName(req.Params, p.name); err != nil {
		return winmod.OperationCheck{}, err
	}
	if err := s.checkPeerAnswers(ctx, tx, req, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	sign, enc := thumbs(req.Params)
	src, err := readFresh[guardian.HostGuardians](ctx, tx, peer, guardian.GuardiansAction, "")
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	dst, err := readFresh[guardian.HostGuardians](ctx, tx, dev.ID, guardian.GuardiansAction, "")
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	if src == nil || dst == nil {
		return winmod.OperationCheck{}, apperr.Conflict(CodeGuardianNotRead, "The guardians of both hosts have not been read in the last few minutes. Keep this dialog open until they are read (both hosts must be online), and try again.")
	}
	if !dst.Available {
		return winmod.OperationCheck{}, apperr.Conflict("guardian_unavailable", "This host has no Host Guardian client, so it cannot hold a guardian.")
	}
	if err := requireExportable(src, sign, enc); err != nil {
		return winmod.OperationCheck{}, err
	}
	if g := findGuardian(dst, sign, enc); g != nil && (g.SigningKeyHere || g.EncryptionKeyHere) {
		return winmod.OperationCheck{}, apperr.Conflict(CodeGuardianHere, "This host already holds that guardian's keys, so there is nothing to copy. Nothing was started.")
	}
	var open bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations WHERE device_id = $1 AND kind = $2 AND settled_at IS NULL
		AND detail->'bind'->>'signingThumbprint' = $3 AND detail->'bind'->>'encryptionThumbprint' = $4)`, dev.ID, guardian.KindReceive, sign, enc).Scan(&open); err != nil {
		return winmod.OperationCheck{}, err
	}
	if open {
		return winmod.OperationCheck{}, apperr.Conflict(CodeGuardianCopyOpen, "Another copy of this guardian to this host is still open. Finish or cancel it in Tasks first. Nothing was started.")
	}
	chk, err := s.checkStart(ctx, tx, req)
	if err != nil {
		return chk, err
	}
	d, ok := chk.Data.(*opData)
	if !ok {
		return chk, errors.New("hyperv: a guardian receive without its check")
	}
	name := guardianName(p.name, d.opID)
	chk.Inject["_guardianName"] = name
	d.peer = &peerData{
		peers: []uuid.UUID{peer},
		detail: map[string]any{detailPairOpID: pairID.String(), detailRole: winmod.PairReceive, "guardianName": name, "sourceName": p.name,
			detailBind: map[string]string{"signingThumbprint": sign, "encryptionThumbprint": enc}},
		audit: map[string]any{"peer": p.name, "peerDeviceId": peer.String(), "pairOpId": pairID.String(), "role": winmod.PairReceive,
			"guardianName": name, "signingThumbprint": sign, "encryptionThumbprint": enc},
	}
	return chk, nil
}

// copyData is what the gate keeps of a send or an import for its audit row.
type copyData struct {
	receive *Record
	notes   map[string]any
}

// copyMismatch refuses a send or an import that does not match its receive.
func copyMismatch(why string) error {
	return apperr.Conflict(CodePairMismatch, "This does not match the copy it names: "+why+" Nothing was sent. Start the copy again.")
}

// waitingReceive checks a guardian receive record waits for its guardian now: younger than ReceiveMaxAge, open, running at its await step,
// read in the last PairReadWithin, not being released, and still holding its one-time key, which it returns.
func (s *Service) waitingReceive(ctx context.Context, tx pgx.Tx, recv *Record) (*receiveKey, error) {
	pd, ok := pairOf(recv)
	if !ok || pd.Role != winmod.PairReceive || recv.Kind != guardian.KindReceive || len(recv.PeerDeviceIDs) != 1 {
		return nil, copyMismatch("the operation it names is not the receive of a guardian copy.")
	}
	var age, seen float64
	if err := tx.QueryRow(ctx, `SELECT extract(epoch FROM now() - created_at), coalesce(extract(epoch FROM now() - last_observed_at), 1e9) FROM hyperv_operations WHERE id = $1`,
		recv.ID).Scan(&age, &seen); err != nil {
		return nil, err
	}
	if recv.Open && age >= ReceiveMaxAge.Seconds() {
		return nil, apperr.Conflict(CodeReceiveStale, "The receiving host was prepared more than an hour ago, so nothing is sent to it. Cancel the copy and start it again.")
	}
	key := receiveKeyOf(recv.Outputs)
	if !recv.Open || recv.State != StateRunning || pd.PairEnding != "" || seen > PairReadWithin.Seconds() || !awaitingNow(recv.Steps) || key == nil {
		return nil, apperr.Conflict(CodeReceiveNotReady, "The receiving host is not waiting for the guardian (or it was not read in the last two minutes). Wait a minute and try again. Nothing was sent.")
	}
	return key, nil
}

// checkGuardianSend is the gate of guardian_send on A: the receive it names waits for it on the host it names, for the same guardian; A's
// fresh guardian read shows that guardian exportable; the receive's one-time key is injected. It records nothing; its audit row is written
// on both hosts (RecordOperation).
func (s *Service) checkGuardianSend(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	dev := req.Device
	recvID, err := uuid.Parse(str(req.Params, winmod.ParamPairOpID))
	if err != nil {
		return winmod.OperationCheck{}, apperr.Invalid("params.pairOpId", "Send the ID of the receive this copy is for.")
	}
	peer, err := uuid.Parse(str(req.Params, winmod.ParamPeerDeviceID))
	if err != nil || peer == dev.ID {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "Name the other Hyper-V host, which receives the guardian.")
	}
	if err := lockHostPair(ctx, tx, dev.ID, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	if err := s.requireOnline(ctx, tx, dev.ID, "host_offline"); err != nil {
		return winmod.OperationCheck{}, err
	}
	if _, err := s.checkReplicaPeerRecord(ctx, tx, req, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	if err := s.checkPeerAnswers(ctx, tx, req, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	recv, err := scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1 FOR UPDATE OF o`, recvID))
	if errors.Is(err, pgx.ErrNoRows) {
		return winmod.OperationCheck{}, copyMismatch("there is no receive with that ID.")
	}
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	pd, _ := pairOf(recv)
	if recv.DeviceID != peer || !slices.Contains(recv.PeerDeviceIDs, dev.ID) {
		return winmod.OperationCheck{}, copyMismatch("the receive is on another host, or waits for another host.")
	}
	sign, enc := thumbs(req.Params)
	if pd.Bind["signingThumbprint"] != sign || pd.Bind["encryptionThumbprint"] != enc {
		return winmod.OperationCheck{}, copyMismatch("the receive waits for another guardian.")
	}
	key, err := s.waitingReceive(ctx, tx, recv)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	src, err := readFresh[guardian.HostGuardians](ctx, tx, dev.ID, guardian.GuardiansAction, "")
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	if src == nil {
		return winmod.OperationCheck{}, apperr.Conflict(CodeGuardianNotRead, "This host's guardians have not been read in the last few minutes. Keep this dialog open until they are read, and try again.")
	}
	if err := requireExportable(src, sign, enc); err != nil {
		return winmod.OperationCheck{}, err
	}
	return winmod.OperationCheck{
		Inject: map[string]any{"_receiveKey": map[string]any{"modulus": key.Modulus, "exponent": key.Exponent, "keyId": key.KeyID}},
		Data:   &copyData{receive: recv, notes: map[string]any{"keyId": key.KeyID, "signingThumbprint": sign, "encryptionThumbprint": enc}},
	}, nil
}

// sendResult is the part of a send's stored result the import reads.
type sendResult struct {
	envelope, sha, keyID, sign, enc string
	length                          int
}

// checkGuardianImport is the gate of guardian_import, after checkControl found the record and checked its epoch: the record is this host's
// receive and waits; the caller may act on the source host; and A sent an envelope for it in the last ten minutes, made for the receive's
// one-time key and for its guardian. The envelope goes into the job as a secret.
func (s *Service) checkGuardianImport(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, rec *Record, chk *winmod.OperationCheck) error {
	if rec.DeviceID != req.Device.ID {
		return apperr.Conflict(codeCopyNotWaiting, "This operation is not a guardian copy to this host, so there is nothing to import.")
	}
	key, err := s.waitingReceive(ctx, tx, rec)
	if err != nil {
		var ae *apperr.Error
		if errors.As(err, &ae) && ae.Code == CodeReceiveNotReady {
			return apperr.Conflict(codeCopyNotWaiting, "This host is not waiting for the guardian now (or it was not read in the last two minutes), so there is nothing to import. Read it again.")
		}
		return err
	}
	pd, _ := pairOf(rec)
	source := rec.PeerDeviceIDs[0]
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, source)
	if err != nil {
		return err
	}
	if err := requireSourceName(req.Params, p.name); err != nil {
		return err
	}
	var r sendResult
	err = tx.QueryRow(ctx, `SELECT data->>'envelope', coalesce(data->>'envelopeSha256', ''), coalesce(data->>'keyId', ''), coalesce(data->>'signingThumbprint', ''),
			coalesce(data->>'encryptionThumbprint', ''), coalesce((data->>'envelopeLength')::int, 0)
		FROM winmod_run_results WHERE device_id = $1 AND action = $2 AND ok AND data->>'pairOpId' = $3 AND data ? 'envelope'
		  AND created_at > now() - make_interval(secs => $4) ORDER BY created_at DESC LIMIT 1`,
		source, guardian.SendAction, rec.ID.String(), guardian.EnvelopeKeep.Seconds()).Scan(&r.envelope, &r.sha, &r.keyID, &r.sign, &r.enc, &r.length)
	if errors.Is(err, pgx.ErrNoRows) {
		return apperr.Conflict(CodeEnvelopeMissing, "The other host has not sent the guardian for this copy in the last ten minutes. Send it again, or cancel the copy.")
	}
	if err != nil {
		return err
	}
	raw, err := base64.StdEncoding.DecodeString(r.envelope)
	sum := sha256.Sum256(raw)
	if err != nil || len(raw) != r.length || hex.EncodeToString(sum[:]) != strings.ToLower(r.sha) || strings.ToLower(r.keyID) != key.KeyID ||
		r.sign != pd.Bind["signingThumbprint"] || r.enc != pd.Bind["encryptionThumbprint"] {
		return apperr.Conflict(CodeGuardianMismatch, "What the other host sent is not the envelope this copy waits for (another guardian, or another one-time key). Nothing was imported. Send it again.")
	}
	chk.Secrets = map[string]string{guardian.EnvelopeSecret: r.envelope}
	d, ok := chk.Data.(*opData)
	if !ok {
		return errors.New("hyperv: an import without its record")
	}
	d.notes = map[string]any{"peer": p.name, "keyId": key.KeyID, "envelopeLength": r.length, "envelopeSha256": strings.ToLower(r.sha),
		"signingThumbprint": r.sign, "encryptionThumbprint": r.enc}
	return nil
}

// recordGuardianSend audits an accepted send on both hosts, under the receive's record: the guardian's thumbprints and the key the envelope
// will be made for.
func (s *Service) recordGuardianSend(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, chk winmod.OperationCheck, job uuid.UUID) error {
	d, ok := chk.Data.(*copyData)
	if !ok {
		return errors.New("hyperv: a guardian send without its check")
	}
	notes := map[string]any{"jobId": job.String(), "source": req.Device.Name}
	for k, v := range d.notes {
		notes[k] = v
	}
	return s.auditOp(ctx, tx, req.Caller.Actor, "hyperv.guardian_send_requested", d.receive, notes)
}

// onGuardianSent audits a send's result on both hosts, under the receive's record: the envelope's length and SHA-256, never the envelope.
// An envelope that is not what its length and SHA-256 say is dropped at once.
func (s *Service) onGuardianSent(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	if ev.Result == nil || !ev.Result.OK {
		return nil
	}
	var sent guardian.Sent
	if err := json.Unmarshal(ev.Result.Data, &sent); err != nil {
		return err
	}
	recv, err := readRecord(ctx, tx, sent.PairOpID)
	if err != nil || recv == nil {
		return err
	}
	raw, derr := base64.StdEncoding.DecodeString(sent.Envelope)
	sum := sha256.Sum256(raw)
	valid := derr == nil && len(raw) == sent.EnvelopeLength && hex.EncodeToString(sum[:]) == strings.ToLower(sent.EnvelopeSHA256)
	if !valid {
		if _, err := tx.Exec(ctx, `DELETE FROM winmod_run_results WHERE run_id = $1`, ev.RunID); err != nil {
			return err
		}
	}
	return s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.guardian_sent", recv, map[string]any{"runId": ev.RunID.String(), "keyId": sent.KeyID,
		"signingThumbprint": sent.SigningThumbprint, "encryptionThumbprint": sent.EncryptionThumbprint, "envelopeLength": sent.EnvelopeLength,
		"envelopeSha256": sent.EnvelopeSHA256, "valid": valid})
}

// onGuardianImported: whatever B answered, the envelopes A made for this receive are dropped (one is used once; a refused one is no use
// either), and an import that succeeded is audited on both hosts with what B added. The record itself settles from the read that follows.
func (s *Service) onGuardianImported(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	id, ok := opIDOf(ev.Params)
	if !ok {
		return nil
	}
	r, err := readRecord(ctx, tx, id.String())
	if err != nil || r == nil || r.Kind != guardian.KindReceive {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM winmod_run_results WHERE action = $1 AND device_id = ANY ($2) AND data->>'pairOpId' = $3`,
		guardian.SendAction, r.PeerDeviceIDs, r.ID.String()); err != nil {
		return err
	}
	if ev.Result == nil || !ev.Result.OK {
		return nil
	}
	var im guardian.Imported
	if err := json.Unmarshal(ev.Result.Data, &im); err != nil {
		return err
	}
	return s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.guardian_imported", r, map[string]any{"runId": ev.RunID.String(),
		"guardianName": im.GuardianName, "signingThumbprint": im.SigningThumbprint, "encryptionThumbprint": im.EncryptionThumbprint,
		"certificatesAdded": im.CertificatesAdded, "exportable": im.Exportable, "keyDeleted": im.KeyDeleted})
}

// expireEnvelopes drops every send's envelope that is older than ten minutes, or whose receive has ended: the whole stored result goes
// (the audit rows keep its length and SHA-256). The job and the rest follow at the job's own retention.
func (s *Service) expireEnvelopes(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `DELETE FROM winmod_run_results r WHERE r.action = $1 AND r.data ? 'envelope'
			AND (r.created_at <= now() - make_interval(secs => $2)
			  OR EXISTS (SELECT 1 FROM hyperv_operations o WHERE o.id::text = lower(r.data->>'pairOpId') AND o.settled_at IS NOT NULL))`,
			guardian.SendAction, guardian.EnvelopeKeep.Seconds())
		return err
	})
}
