package hyperv

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
)

// The vTPM checks (ADR-0115 section 8; W3-6a). Both read only what the hosts last said: the stored results of the guardian package's reads,
// which the console takes while its dialog is open. A read older than TPMReadMaxAge is no evidence, and the server never decides on a record.
//
//   - RequireTPMOpenable is "can the destination open it" (section 8.3), EasyRMM's own: Hyper-V's migratable check does not catch a key
//     protector the destination cannot open (S3: the move fails at about 4 %), and Compare-VM reports nothing either (S6). Every flow that
//     starts a VM's copy on another host calls it: Replica enable, the planned failover and its switch-over today; the moves of W3-3, the
//     unplanned failover (W3-7b) and the cluster move (W3-8b) when they are built.
//   - checkTPMGrant is the preflight of vm_tpm_grant_host (section 8.4): it injects the other host's public guardian, as that host last
//     exported it, with the thumbprints its own guardian read gave.

// TPMReadMaxAge is how recent a read of a VM's TPM, or of a host's guardians, must be for a check to use it.
const TPMReadMaxAge = 10 * time.Minute

// maxGuardianText is the longest public guardian the server injects: Export-HgsGuardian's XML was 5,914 bytes (7,888 as base64, S6), and
// the host refuses one over 12 KiB.
const maxGuardianText = 16384

const (
	// CodeTPMDestinationCannotOpen refuses a move or failover to a host that cannot open the VM's TPM.
	CodeTPMDestinationCannotOpen = "tpm_destination_cannot_open"
	// CodeReplicaTPMUnprotected refuses replication to a host that could not open the replica's TPM.
	CodeReplicaTPMUnprotected = "replica_tpm_unprotected"
	// CodeTPMStateUnknown: the reads the check needs are missing or old.
	CodeTPMStateUnknown = "tpm_state_unknown"
	// CodeGuardianNotRead: the grant's other host has not been read (its guardians and its public guardian).
	CodeGuardianNotRead = "guardian_not_read"
	// CodeGuardianMismatch: what the other host exported is not the local guardian its guardian read shows (the host refuses the same code).
	CodeGuardianMismatch = "guardian_mismatch"
)

// TPMVerdict is what the reads say about a VM's TPM on a destination.
type TPMVerdict string

const (
	TPMNone       TPMVerdict = "none"        // the VM uses no key protector: nothing to open
	TPMOpens      TPMVerdict = "opens"       // the destination holds a key of the protector, or both hosts are guarded by the same HGS
	TPMCannotOpen TPMVerdict = "cannot_open" // it does not
	TPMUnknown    TPMVerdict = "unknown"     // a read is missing, old, or could not read the protector
)

// TPMReads are the reads a verdict is made from; nil is a read that is missing or older than TPMReadMaxAge.
type TPMReads struct {
	// Source is vm_tpm_status of the VM on the host it runs on now.
	Source *guardian.TPMStatus
	// DestinationVM is vm_tpm_status of the same VM on the destination, when it has a copy there (a replica).
	DestinationVM *guardian.TPMStatus
	// SourceHost and Destination are host_guardians of the two hosts.
	SourceHost  *guardian.HostGuardians
	Destination *guardian.HostGuardians
}

// Verdict decides. A copy the destination holds already (a replica) is the protector that will be opened there, so its own read decides
// when there is one; otherwise the source's protector is matched with the destination's guardians by both thumbprints, and the guardian
// must have its private encryption key there.
func (r TPMReads) Verdict() TPMVerdict {
	if d := r.DestinationVM; d != nil && d.NeedsProtector && d.Protector.Readable && d.HostCanOpen != nil {
		if *d.HostCanOpen || sameHGS(r.SourceHost, r.Destination) {
			return TPMOpens
		}
		return TPMCannotOpen
	}
	src := r.Source
	if src == nil {
		// No read of the source (the unplanned failover's source is down): the destination's own copy, which is what starts there, decides
		// alone. A copy that needs no key protector has nothing to open; anything else is unknown.
		if d := r.DestinationVM; d != nil && !d.NeedsProtector {
			return TPMNone
		}
		return TPMUnknown
	}
	if !src.NeedsProtector {
		return TPMNone
	}
	if !src.Protector.Readable || src.Protector.Owner == nil || r.Destination == nil {
		return TPMUnknown
	}
	if !r.Destination.Available {
		return TPMCannotOpen
	}
	named := append([]guardian.Guardian{*src.Protector.Owner}, src.Protector.Guardians...)
	for _, g := range named {
		for _, h := range r.Destination.Guardians {
			if h.EncryptionKeyHere && sameGuardian(g, h.Guardian) {
				return TPMOpens
			}
		}
	}
	if sameHGS(r.SourceHost, r.Destination) {
		return TPMOpens
	}
	if r.Destination.Truncated {
		return TPMUnknown
	}
	return TPMCannotOpen
}

func sameGuardian(a, b guardian.Guardian) bool {
	return a.SigningThumbprint != "" && a.EncryptionThumbprint != "" &&
		strings.EqualFold(a.SigningThumbprint, b.SigningThumbprint) && strings.EqualFold(a.EncryptionThumbprint, b.EncryptionThumbprint)
}

// sameHGS: both hosts are guarded by the same Host Guardian Service and have passed attestation, so its key protection server releases the
// keys to either.
func sameHGS(a, b *guardian.HostGuardians) bool {
	if a == nil || b == nil || a.HGS == nil || b.HGS == nil {
		return false
	}
	ok := func(h *guardian.HGSClient) bool {
		return h.Mode == "host_guardian_service" && h.Guarded && h.Attestation == "passed" && h.KeyProtectionServerURL != ""
	}
	return ok(a.HGS) && ok(b.HGS) && strings.EqualFold(a.HGS.KeyProtectionServerURL, b.HGS.KeyProtectionServerURL)
}

// TPMCheck names a VM whose copy is about to run on another host: Source is the host it runs on now, Destination the one it will run on,
// and Code the refusal when the destination cannot open its TPM (CodeTPMDestinationCannotOpen, or CodeReplicaTPMUnprotected for Replica).
type TPMCheck struct {
	Source, Destination uuid.UUID
	VMID                string
	Code                string
}

// RequireTPMOpenable refuses unless the destination can open the VM's TPM, or the VM has none. It reads, never writes, and runs in the
// caller's transaction (a preflight).
func (s *Service) RequireTPMOpenable(ctx context.Context, tx pgx.Tx, c TPMCheck) error {
	r, err := readTPM(ctx, tx, c.Source, c.Destination, c.VMID)
	if err != nil {
		return err
	}
	switch r.Verdict() {
	case TPMNone, TPMOpens:
		return nil
	case TPMUnknown:
		return apperr.Conflict(CodeTPMStateUnknown, "The server has no recent read of this virtual machine's TPM, or of the other host's guardians, so it cannot tell whether the other host can open the TPM. Keep this dialog open until both are read (both hosts must be online), and try again.")
	}
	if c.Code == CodeReplicaTPMUnprotected {
		return apperr.Conflict(CodeReplicaTPMUnprotected, "The replica host cannot open this virtual machine's TPM, so its replica would not start after a failover. Let that host open it first (the virtual machine's Settings, Security: Let another host open it), then turn on replication.")
	}
	return apperr.Conflict(CodeTPMDestinationCannotOpen, "The other host cannot open this virtual machine's TPM, so the virtual machine would not start there. Let that host open it first (the virtual machine's Settings, Security: Let another host open it), then try again.")
}

func readTPM(ctx context.Context, tx pgx.Tx, source, dest uuid.UUID, vmID string) (TPMReads, error) {
	var r TPMReads
	key, err := vmParamsKey(vmID)
	if err != nil {
		return r, err
	}
	if r.Source, err = readFresh[guardian.TPMStatus](ctx, tx, source, guardian.StatusAction, key); err != nil {
		return r, err
	}
	if r.DestinationVM, err = readFresh[guardian.TPMStatus](ctx, tx, dest, guardian.StatusAction, key); err != nil {
		return r, err
	}
	if r.SourceHost, err = readFresh[guardian.HostGuardians](ctx, tx, source, guardian.GuardiansAction, ""); err != nil {
		return r, err
	}
	if r.Destination, err = readFresh[guardian.HostGuardians](ctx, tx, dest, guardian.GuardiansAction, ""); err != nil {
		return r, err
	}
	// A read of another VM is no read of this one.
	vm := strings.ToLower(vmID)
	if r.Source != nil && !strings.EqualFold(r.Source.VMID, vm) {
		r.Source = nil
	}
	if r.DestinationVM != nil && !strings.EqualFold(r.DestinationVM.VMID, vm) {
		r.DestinationVM = nil
	}
	return r, nil
}

// vmParamsKey is the stored read's key for the params {vmId} the console reads vm_tpm_status with (VM IDs are lower case, as Hyper-V's
// scripts print them).
func vmParamsKey(vmID string) (string, error) {
	b, err := json.Marshal(map[string]string{"vmId": strings.ToLower(vmID)})
	if err != nil {
		return "", err
	}
	return winmod.ParamsKey(b)
}

// readFresh is a device's stored result of a read, decoded, when it is at most TPMReadMaxAge old; nil otherwise (missing, old, or not
// the shape the action answers).
func readFresh[T any](ctx context.Context, tx pgx.Tx, device uuid.UUID, action, paramsHash string) (*T, error) {
	var data []byte
	var age float64
	err := tx.QueryRow(ctx, `SELECT data, extract(epoch FROM now() - taken_at)::float8 FROM windows_module_snapshots
		WHERE device_id = $1 AND action = $2 AND params_hash = $3`, device, action, paramsHash).Scan(&data, &age)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if dur(age) > TPMReadMaxAge {
		return nil, nil
	}
	var v T
	if json.Unmarshal(data, &v) != nil {
		return nil, nil //nolint:nilerr // an unreadable snapshot is no evidence
	}
	return &v, nil
}

// lockHostPair locks two hosts in one order, so that two requests that name the same two hosts cannot wait for each other.
func lockHostPair(ctx context.Context, tx pgx.Tx, a, b uuid.UUID) error {
	first, second := a, b
	if b.String() < a.String() {
		first, second = b, a
	}
	if err := lockHost(ctx, tx, first); err != nil {
		return err
	}
	return lockHost(ctx, tx, second)
}

// checkTPMGrant is the preflight of vm_tpm_grant_host. The other host (B) is only read: its stored public guardian must be fresh, and must be
// the local guardian (both private keys there) of its own fresh guardian read. B is not held and is not the record's peer, since nothing
// changes on it; the record's audit row names it, with the guardian's thumbprints, length and SHA-256 (never the guardian itself).
func (s *Service) checkTPMGrant(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	dev := req.Device
	peer, err := uuid.Parse(str(req.Params, "peerDeviceId"))
	if err != nil {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "Name the other Hyper-V host.")
	}
	if peer == dev.ID {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "The other host must be another computer.")
	}
	if err := lockHostPair(ctx, tx, dev.ID, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	// B is a device of this organization, and the caller holds hyperv.trust at its site as well.
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, peer)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	chk, err := s.checkStart(ctx, tx, req)
	if err != nil {
		return chk, err
	}
	exp, err := readFresh[guardian.PublicGuardian](ctx, tx, peer, guardian.ExportAction, "")
	if err != nil {
		return chk, err
	}
	hg, err := readFresh[guardian.HostGuardians](ctx, tx, peer, guardian.GuardiansAction, "")
	if err != nil {
		return chk, err
	}
	if exp == nil || hg == nil {
		return chk, apperr.Conflict(CodeGuardianNotRead, "The other host's guardian has not been read in the last few minutes. Keep this dialog open until it is read (that host must be online), and try again.")
	}
	if err := checkPublicGuardian(exp, hg); err != nil {
		return chk, err
	}
	d, ok := chk.Data.(*opData)
	if !ok {
		return chk, errors.New("hyperv: a grant without its check")
	}
	name := guardianName(p.name, d.opID)
	chk.Inject["_guardian"] = exp.Metadata
	chk.Inject["_guardianThumbprints"] = map[string]any{"signing": strings.ToUpper(exp.SigningThumbprint), "encryption": strings.ToUpper(exp.EncryptionThumbprint)}
	chk.Inject["_guardianName"] = name
	d.peer = &peerData{
		detail: map[string]any{"peerDeviceId": peer.String(), "guardianName": name, "signingThumbprint": exp.SigningThumbprint, "encryptionThumbprint": exp.EncryptionThumbprint},
		audit: map[string]any{"peer": p.name, "peerDeviceId": peer.String(), "guardianName": name, "signingThumbprint": exp.SigningThumbprint,
			"encryptionThumbprint": exp.EncryptionThumbprint, "guardianLength": exp.Length, "guardianSha256": exp.SHA256},
	}
	return chk, nil
}

// checkPublicGuardian: the exported text is what its length and SHA-256 say, and its thumbprints are those of the host's local guardian
// (both private keys on that host) in its own guardian read. The host parses the text again and refuses guardian_mismatch on any difference.
func checkPublicGuardian(exp *guardian.PublicGuardian, hg *guardian.HostGuardians) error {
	mismatch := apperr.Conflict(CodeGuardianMismatch, "What the other host exported is not the guardian its own read shows. Nothing was started. Read the other host again.")
	if exp.Metadata == "" || len(exp.Metadata) > maxGuardianText {
		return mismatch
	}
	raw, err := base64.StdEncoding.DecodeString(exp.Metadata)
	if err != nil || len(raw) != exp.Length {
		return mismatch
	}
	sum := sha256.Sum256(raw)
	if !strings.EqualFold(hex.EncodeToString(sum[:]), exp.SHA256) {
		return mismatch
	}
	want := guardian.Guardian{SigningThumbprint: exp.SigningThumbprint, EncryptionThumbprint: exp.EncryptionThumbprint}
	for _, g := range hg.Guardians {
		if g.Local && g.SigningKeyHere && g.EncryptionKeyHere && sameGuardian(want, g.Guardian) {
			return nil
		}
	}
	return mismatch
}

// guardianName is the name the grant gives the other host's guardian on this host: "EasyRMM <host> <opId8>", the host's name kept to
// letters, digits and dashes (the host checks the same pattern), so that a person who lists the guardians sees whose it is.
func guardianName(host string, op uuid.UUID) string {
	var b strings.Builder
	for _, r := range host {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-':
			b.WriteRune(r)
		default:
			b.WriteByte('-')
		}
		if b.Len() >= 40 {
			break
		}
	}
	n := strings.Trim(b.String(), "-")
	if n == "" {
		n = "host"
	}
	return "EasyRMM " + n + " " + op.String()[:8]
}
