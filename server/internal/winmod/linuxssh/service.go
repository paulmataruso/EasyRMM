package linuxssh

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"path/filepath"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Keystore is what the module asks of the keystore (WP-K).
type Keystore interface {
	OrgCredentialKey(ctx context.Context, org uuid.UUID) (*keystore.CredentialKey, error)
	StoreSealedCredential(ctx context.Context, c access.Caller, in keystore.SealedCredential) (*keystore.Credential, error)
	ReadForJobTx(ctx context.Context, tx pgx.Tx, c access.Caller, credential uuid.UUID, kinds []string, purpose string, details map[string]any) (*keystore.JobSecret, error)
}

// Runner starts a winmod action (jobs.Service).
type Runner interface {
	RunWinmod(ctx context.Context, c access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error)
}

// Service is the module's server side: the keys it keeps, the changes it opens, and the Deployer the key library uses.
// It is made first, so that the catalog can name its Prepare; Wire gives it what it works with.
type Service struct {
	db     *database.DB
	audit  *audit.Logger
	ks     Keystore
	run    Runner
	change *changes.Service
	log    *slog.Logger
}

// New makes the service. Nothing works until Wire; the catalog (Actions) does.
func New() *Service { return &Service{} }

// Wire gives the service its parts and registers the module with the rest of the server: the device-change gate and
// the keep, revert and status jobs of its changes, the result hook that stores keys and settles changes, and the
// credential key an action that seals a secret is sent.
func (s *Service) Wire(db *database.DB, auditLog *audit.Logger, ks Keystore, js *jobs.Service, ch *changes.Service, log *slog.Logger) {
	s.db, s.audit, s.ks, s.run, s.change, s.log = db, auditLog, ks, js, ch, log
	var gated []string
	for _, a := range s.Actions() {
		if a.Change != nil || a.Name == Name(ActServiceRestart) {
			gated = append(gated, a.Name)
		}
	}
	ch.RegisterWrites(jobs.KindWinmod, gated...)
	ch.RegisterModule(changes.Module{
		Name: ChangeModule, Perm: rbac.PermDeviceHarden,
		Keep: func(c changes.Change) jobs.NativeJob { return controlJob(c, "change_keep", "Keep the sshd change") },
		Revert: func(c changes.Change) jobs.NativeJob {
			return controlJob(c, "change_revert", "Put the sshd change back")
		},
		Status: func(c changes.Change) jobs.NativeJob {
			return controlJob(c, "change_status", "Read the sshd change's record")
		},
	})
	js.RegisterNative(jobs.KindLinuxSSH, s.recordControl)
	js.OnWinmodResult(s.onResult)
	js.SetCredentialKeys(credentialKeys{ks})
}

type credentialKeys struct{ ks Keystore }

func (k credentialKeys) CredentialKey(ctx context.Context, org uuid.UUID) (uuid.UUID, []byte, error) {
	key, err := k.ks.OrgCredentialKey(ctx, org)
	if err != nil {
		return uuid.Nil, nil, err
	}
	return key.ID, key.Public, nil
}

// controlJob is the keep, revert-now or status job of a change: native, on the computer, never gated.
func controlJob(c changes.Change, action, label string) jobs.NativeJob {
	params, _ := json.Marshal(map[string]any{ParamAction: action, winmod.ParamOpID: c.ID.String()})
	payload, _ := json.Marshal(map[string]string{"action": action, "opId": c.ID.String()})
	return jobs.NativeJob{
		Kind: jobs.KindLinuxSSH, Name: label, Shell: agentproto.ShellNative, Body: agentproto.NativeLinuxSSH, Args: []string{},
		Timeout: 60, Payload: payload, Params: params, Perm: rbac.PermDeviceHarden, Verb: "change sshd", Platform: "linux",
		AuditAction: "linux_ssh." + action, Details: map[string]any{"opId": c.ID.String()},
	}
}

// ChangeRecord is the data of a control job's result: the host's record of the change.
type ChangeRecord struct {
	OpID     string `json:"opId"`
	State    string `json:"state"`
	Deadline string `json:"deadline,omitempty"`
	// Reason and Failed say why a change was refused or what a revert could not put back (paths and names only).
	Reason string   `json:"reason,omitempty"`
	Failed []string `json:"failed,omitempty"`
}

// AddAuthorizedKey is the Deployer of the key library (sshkeys.Deployer): it adds a library key to an account (sshkeys.Deployer): the module's authkey_add action, with the typed
// confirmation the action wants. The action needs a step-up, so the console performs one before it deploys.
func (s *Service) AddAuthorizedKey(ctx context.Context, c access.Caller, deviceID uuid.UUID, user, line string) (uuid.UUID, error) {
	if s.run == nil {
		return uuid.Nil, apperr.Unavailable("ssh_not_available", "Adding keys to computers is not available on this server.")
	}
	params, err := json.Marshal(map[string]any{"user": user, "key": line})
	if err != nil {
		return uuid.Nil, err
	}
	name := Name(ActAuthKeyAdd)
	run, err := s.run.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: deviceID, Action: name, Params: params, Confirm: name + ":" + user})
	if err != nil {
		return uuid.Nil, err
	}
	return run.JobID, nil
}

// prepareAction is every action's Prepare: it names the action to the agent and, for a restore, reads the key.
func (s *Service) prepareAction(name string) func(context.Context, pgx.Tx, winmod.PrepareRequest) (*winmod.Prepared, error) {
	return func(ctx context.Context, tx pgx.Tx, req winmod.PrepareRequest) (*winmod.Prepared, error) {
		p := &winmod.Prepared{Inject: map[string]any{ParamAction: name}}
		switch name {
		case ActHostKeyRestore:
			return s.prepareRestore(ctx, tx, req, p, "host", "ssh_host_key")
		case ActUserKeyRestore:
			return s.prepareRestore(ctx, tx, req, p, "user", "ssh_key")
		case ActUserKeyBackup, ActHostKeyBackup, ActUserKeyGenerate, ActHostKeyRegenerate:
			// Sealing needs the key the job was given: the agent refuses without it (keystore_required).
		}
		return p, nil
	}
}

// prepareRestore finds the backed-up key a restore names, checks the caller may read it, and reads it from the
// keystore: the private key goes to the agent as a secret parameter (sealed apart in the job, delivered once), with
// the fingerprint and public key the agent checks it against. Reading is audited by the keystore (credential.reveal,
// purpose ssh_restore). A key of another computer needs device.harden on both sites (critic M12); another
// organization's key is not found.
func (s *Service) prepareRestore(ctx context.Context, tx pgx.Tx, req winmod.PrepareRequest, p *winmod.Prepared, kind, credKind string) (*winmod.Prepared, error) {
	if s.ks == nil {
		return nil, apperr.Unavailable("keystore_unavailable", "The keystore is not available on this server.")
	}
	id, err := uuid.Parse(str(req.Params["keyId"]))
	if err != nil {
		return nil, apperr.Invalid("keyId", "Choose a backed-up key.")
	}
	var (
		org, site, device uuid.UUID
		credential        *uuid.UUID
		fp, path          string
		dev               *uuid.UUID
		k                 string
	)
	err = tx.QueryRow(ctx, `SELECT organization_id, site_id, device_id, credential_id, kind, fingerprint_sha256, path
		FROM ssh_keys WHERE id = $1`, id).Scan(&org, &site, &dev, &credential, &k, &fp, &path)
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && (org != req.Device.Org || k != kind)) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if dev != nil {
		device = *dev
	}
	if device != req.Device.ID || site != req.Device.Site {
		// Another computer's key: the caller must be able to harden that site too.
		if err := req.Caller.Require(rbac.PermDeviceHarden, rbac.Site(org, site)); err != nil {
			return nil, err
		}
	}
	if credential == nil {
		return nil, apperr.Conflict("key_not_kept", "The sealed copy of this key is gone.")
	}
	secret, err := s.ks.ReadForJobTx(ctx, tx, access.System("linuxssh"), *credential, []string{credKind}, "ssh_restore", map[string]any{
		"keyId": id.String(), "deviceId": req.Device.ID.String(), "fromDevice": device.String(), "action": req.Action.Name})
	if err != nil {
		return nil, err
	}
	defer secret.Wipe()
	// The agent takes the key as the secret parameter "secret", and writes it only if it has this fingerprint.
	p.Secrets = map[string]string{"secret": string(secret.Secret)}
	p.Inject["fingerprint"] = fp
	if kind == "user" {
		p.Inject["name"] = filepath.Base(path)
	} else {
		p.Inject["path"] = path
	}
	return p, nil
}

func str(v any) string {
	s, _ := v.(string)
	return s
}

// onResult is the result hook: it keeps what a finished action leaves with the server.
func (s *Service) onResult(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
	if ev.Action.Module != "linux_ssh" {
		return nil
	}
	short := strings.TrimPrefix(ev.Action.Name, "linux_ssh.")
	if ev.Action.Change != nil {
		if err := s.settleApply(ctx, tx, ev); err != nil {
			return err
		}
	}
	if !ev.Result.OK {
		return nil
	}
	switch short {
	case ActConfigPreview:
		s.recordPreview(ctx, ev)
	case ActHostKeyBackup:
		return s.keepKeys(ctx, tx, ev, "host", "backup")
	case ActHostKeyRegenerate:
		return s.keepKeys(ctx, tx, ev, "host", "regenerated")
	case ActUserKeyGenerate:
		return s.keepKeys(ctx, tx, ev, "user", "generated")
	case ActUserKeyBackup:
		return s.keepKeys(ctx, tx, ev, "user", "backup")
	case ActHostKeyRestore, ActUserKeyRestore:
		return s.keepRestored(ctx, tx, ev, short)
	}
	return nil
}

// recordPreview tells the changes service that a preview of this specification ran, so that an apply of the same
// specification may follow. A failure only means the apply asks for a new preview.
func (s *Service) recordPreview(ctx context.Context, ev jobs.WinmodResultEvent) {
	opID, _, spec, sha, err := winmod.ChangeSpecOf(ev.Params, specIgnore...)
	if err != nil || opID == uuid.Nil {
		return
	}
	if err := s.change.Preview(ctx, access.System("linuxssh"), ev.DeviceID, ChangeModule, opID, sha, spec, ev.Result.Data); err != nil {
		s.log.Warn("linux_ssh: recording a preview failed", "device", ev.DeviceID, "error", err)
	}
}

// settleApply puts the host's word on an action that opened a change into the change's record.
func (s *Service) settleApply(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
	opID, _, _, _, err := winmod.ChangeSpecOf(ev.Params, specIgnore...)
	if err != nil || opID == uuid.Nil {
		return nil //nolint:nilerr // an action that opened no change has nothing to settle
	}
	rec := changes.HostRecord{State: changes.HostRefused}
	if ev.Result.OK {
		var st struct {
			Change *ChangeState `json:"change"`
		}
		_ = json.Unmarshal(ev.Result.Data, &st)
		if st.Change != nil {
			rec = changes.HostRecord{State: st.Change.State, Detail: ev.Result.Data}
			if t, err := parseTime(st.Change.Deadline); err == nil {
				rec.Deadline = &t
			}
		}
	} else if ev.Result.Error != nil && ev.Result.Error.Code == "probe_failed" {
		// The host's own check failed and it put the change back at once.
		rec.State = changes.HostReverted
	}
	if rec.State == "refused" {
		rec.State = changes.HostRefused
	}
	return s.change.Settle(ctx, tx, opID, rec)
}

// recordControl reads the result of a keep, revert-now or status job: the host's record of the change.
func (s *Service) recordControl(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	var pl struct{ Action, OpID string }
	if err := json.Unmarshal(r.Payload, &pl); err != nil {
		return jobs.RefusedResult("had no record of its change")
	}
	opID, err := uuid.Parse(pl.OpID)
	if err != nil {
		return jobs.RefusedResult("had no record of its change")
	}
	data, err := lastResult(r.Stdout)
	if err != nil {
		return jobs.RefusedResult("did not print a valid result")
	}
	var rec ChangeRecord
	if err := json.Unmarshal(data, &rec); err != nil {
		return jobs.RefusedResult("did not print a valid record of the change")
	}
	hr := changes.HostRecord{State: rec.State}
	if t, err := parseTime(rec.Deadline); err == nil {
		hr.Deadline = &t
	}
	detail := map[string]any{"reason": rec.Reason, "failed": rec.Failed}
	hr.Detail, _ = json.Marshal(detail)
	if !slices.Contains([]string{changes.HostArmed, changes.HostKept, changes.HostReverting, changes.HostReverted, changes.HostAlreadyReverted,
		changes.HostRevertFailed, changes.HostRefused, changes.HostUnknown}, hr.State) {
		return jobs.RefusedResult("reported a state of the change that is not known")
	}
	return s.change.Settle(ctx, tx, opID, hr)
}

// lastResult returns the data of the last line of a native job's output.
func lastResult(stdout string) (json.RawMessage, error) {
	lines := strings.Split(strings.TrimRight(stdout, "\r\n \t"), "\n")
	body, ok := strings.CutPrefix(strings.TrimSpace(lines[len(lines)-1]), winmod.ResultPrefix)
	if !ok {
		return nil, winmod.ErrResultShape
	}
	var env struct {
		OK   bool            `json:"ok"`
		Data json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal([]byte(body), &env); err != nil || !env.OK {
		return nil, winmod.ErrResultShape
	}
	return env.Data, nil
}
