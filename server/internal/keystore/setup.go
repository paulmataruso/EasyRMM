package keystore

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"maps"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Setting the keystore up and keeping it from the console (ADR-0081, amended
// 2026-11-30): nothing here needs a command at the host. Every operation asks
// for the platform's settings permission and a step-up, is audited without
// any secret, and is relayed to the keystore, which decides: it refuses them
// all where EASYRMM_KEYSTORE_CONSOLE_SETUP is off, counts wrong passphrases
// and codes, and starts over only a keystore that has wrapped nothing.

// Audit actions of the console's keystore operations.
const (
	ActionSetUp          = "keystore.set_up"
	ActionUnseal         = "keystore.unseal"
	ActionRecoveryVerify = "keystore.recovery_verify"
	// ActionRecoveryConfirm: a version made active with no code typed back.
	ActionRecoveryConfirm = "keystore.recovery_confirm"
	ActionBundle          = "keystore.bundle_download"
	ActionStartOver       = "keystore.start_over"
	ActionNewVersion      = "keystore.new_version"
	// ActionRecoveryFile: the recovery file was taken (the keystore's part of
	// it, which has no code). ActionRestore: the keystore was given its keys
	// back from a recovery file and the code.
	ActionRecoveryFile = "keystore.recovery_file_download"
	ActionRestore      = "keystore.restore"
	// ActionRestoreLost: KEK versions a partial restore left out were brought
	// back into the open keystore from a recovery file.
	ActionRestoreLost = "keystore.restore_lost"
	// ActionChangeProtection: every KEK version was sealed again under
	// another protection. The details name the new mode, never a passphrase.
	ActionChangeProtection = "keystore.change_protection"
)

// MinPassphrase is the shortest passphrase the keystore accepts (the
// keystore checks it again).
const MinPassphrase = 16

// maxSecret bounds a passphrase or a recovery code the console sends.
const maxSecret = 1024

// maxRecoveryFile bounds a recovery file a restore is given: it has to fit
// one request to the keystore (MaxMessage) once it is encoded.
const maxRecoveryFile = 32 << 10

// SetUpResult is the answer to setting the keystore up: the recovery code,
// which the console shows once and nothing stores.
type SetUpResult struct {
	RecoveryCode string `json:"recoveryCode"`
	Version      int    `json:"version"`
}

// say turns the keystore's message into a sentence for a person.
func say(msg string) string {
	msg = strings.TrimSpace(strings.TrimPrefix(msg, "keystore: "))
	if msg == "" {
		return "The keystore refused."
	}
	r, n := utf8.DecodeRuneInString(msg)
	msg = string(unicode.ToUpper(r)) + msg[n:]
	if !strings.HasSuffix(msg, ".") {
		msg += "."
	}
	return msg
}

// setupError is the keystore's answer as the console shows it. field is the
// input a wrong passphrase or code belongs to.
func setupError(err error, field string) error {
	var re *RemoteError
	if !errors.As(err, &re) {
		return apperr.Unavailable("keystore_unavailable", "The keystore did not answer. Its container may be stopped or still starting.")
	}
	msg := say(re.Msg)
	switch re.Code {
	case CodeDenied, CodeBadRequest:
		if field == "" {
			return apperr.Conflict("keystore_"+re.Code, msg)
		}
		return apperr.Invalid(field, msg)
	case CodeLimit:
		return apperr.TooMany("keystore_attempts", msg, 10*time.Minute)
	case CodeConsoleOff, CodeRefused, CodeSealed, CodeUninitialised, CodeNotVerified, CodeVersionLost, CodeTPMPolicy:
		return apperr.Conflict("keystore_"+re.Code, msg)
	}
	return err
}

// console checks the caller, relays one operation to the keystore and audits
// what came of it. The request's secrets are cleared before it returns.
func (s *Service) console(ctx context.Context, c access.Caller, action, field string, req Request) (*Response, error) {
	defer clear(req.Passphrase)
	defer clear(req.Current)
	defer clear(req.Code)
	defer clear(req.File)
	if c.Principal == nil || !c.CanGlobal(rbac.PermSettingsManage) {
		return nil, apperr.Forbidden()
	}
	details := map[string]any{}
	if req.Mode != "" {
		details["mode"] = req.Mode
	}
	if req.Version != 0 {
		details["version"] = req.Version
	}
	record := func(o audit.Outcome, code string) {
		d := maps.Clone(details)
		if code != "" {
			d["code"] = code
		}
		s.warn("auditing "+action, s.audit.Record(context.WithoutCancel(ctx), audit.Event{
			Actor: c.Actor, Action: action, Outcome: o, TargetType: "keystore", Details: d,
		}))
	}
	if s.stepUp == nil {
		record(audit.Denied, "no_step_up")
		return nil, apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		record(audit.Denied, "step_up_required")
		return nil, err
	}
	d, ok := s.ks.(Doer)
	if !ok {
		record(audit.Failure, StateUnavailable)
		return nil, apperr.Unavailable("keystore_unavailable", "This deployment has no keystore.")
	}
	r, err := d.Do(ctx, req)
	s.RefreshStatus(ctx)
	if err != nil {
		code := StateUnavailable
		var re *RemoteError
		if errors.As(err, &re) {
			code = re.Code
		}
		record(audit.Failure, code)
		return nil, setupError(err, field)
	}
	record(audit.Success, "")
	return r, nil
}

// checkProtection says whether the protection the console named, and its
// passphrase, can be sent to the keystore, which checks them again.
func checkProtection(mode string, passphrase []byte) error {
	switch mode {
	case ModePassphrase:
		if utf8.RuneCount(passphrase) < MinPassphrase || len(passphrase) > maxSecret {
			return apperr.Invalid("passphrase", "The passphrase must be at least 16 characters.")
		}
	case ModeTPM, ModeFile:
		if len(passphrase) != 0 {
			return apperr.Invalid("passphrase", "Only the passphrase protection takes a passphrase.")
		}
	default:
		return apperr.Invalid("mode", "Choose how the keystore's key is protected.")
	}
	return nil
}

// SetUp makes the keystore with the protection the operator chose:
// "tpm", "passphrase" or "file". The answer carries the recovery code. The
// keystore wraps nothing until VerifyRecovery proves the code and the bundle.
func (s *Service) SetUp(ctx context.Context, c access.Caller, mode string, passphrase []byte) (*SetUpResult, error) {
	defer clear(passphrase)
	if err := checkProtection(mode, passphrase); err != nil {
		return nil, err
	}
	r, err := s.console(ctx, c, ActionSetUp, "passphrase", Request{Op: OpWebInit, Mode: mode, Passphrase: passphrase})
	if err != nil {
		return nil, err
	}
	return &SetUpResult{RecoveryCode: r.RecoveryCode, Version: r.Version}, nil
}

// SuggestPassphrase returns a generated six-word passphrase for the setup form.
// It is random words, kept nowhere and audited as nothing; only a person who
// may manage the platform's settings asks.
func (s *Service) SuggestPassphrase(c access.Caller) (string, error) {
	if !c.CanGlobal(rbac.PermSettingsManage) {
		return "", apperr.Forbidden()
	}
	return GeneratePassphrase(0)
}

// Unseal opens a passphrase keystore after a restart.
func (s *Service) Unseal(ctx context.Context, c access.Caller, passphrase []byte) (PlatformStatus, error) {
	defer clear(passphrase)
	if len(passphrase) == 0 || len(passphrase) > maxSecret {
		return PlatformStatus{}, apperr.Invalid("passphrase", "Enter the keystore's passphrase.")
	}
	if _, err := s.console(ctx, c, ActionUnseal, "passphrase", Request{Op: OpWebUnseal, Passphrase: passphrase}); err != nil {
		return PlatformStatus{}, err
	}
	return s.Platform(ctx, c)
}

// VerifyRecovery proves that a KEK version's bundle opens with the recovery
// code. The bundle is the keystore's own of that version.
func (s *Service) VerifyRecovery(ctx context.Context, c access.Caller, version int, code []byte) (int, error) {
	defer clear(code)
	if version < 1 {
		return 0, apperr.Invalid("version", "Say which key version to verify.")
	}
	if len(code) == 0 || len(code) > maxSecret {
		return 0, apperr.Invalid("code", "Enter the recovery code.")
	}
	r, err := s.console(ctx, c, ActionRecoveryVerify, "code", Request{Op: OpWebVerifyRecovery, Version: version, Code: code})
	if err != nil {
		return 0, err
	}
	return r.Version, nil
}

// ConfirmRecovery finishes a KEK version's setup without the recovery code
// typed back: the keystore proved at setup that the code opens the bundle,
// the bundle was downloaded, and the operator says both are saved.
func (s *Service) ConfirmRecovery(ctx context.Context, c access.Caller, version int) (int, error) {
	if version < 1 {
		return 0, apperr.Invalid("version", "Say which key version to finish.")
	}
	r, err := s.console(ctx, c, ActionRecoveryConfirm, "", Request{Op: OpWebConfirm, Version: version})
	if err != nil {
		return 0, err
	}
	return r.Version, nil
}

// RecoveryBundle returns a KEK version's recovery bundle for the operator to
// keep offline. It opens nothing without the recovery code.
func (s *Service) RecoveryBundle(ctx context.Context, c access.Caller, version int) ([]byte, error) {
	if version < 1 {
		return nil, apperr.NotFound()
	}
	r, err := s.console(ctx, c, ActionBundle, "", Request{Op: OpWebBundle, Version: version})
	if err != nil {
		return nil, err
	}
	return r.Bundle, nil
}

// RecoveryFile returns everything a restore needs but the recovery code: the
// recovery salt and every KEK version's bundle. The console adds the code in
// the browser for the operator who keeps one file; the server never has both.
func (s *Service) RecoveryFile(ctx context.Context, c access.Caller) ([]byte, error) {
	r, err := s.console(ctx, c, ActionRecoveryFile, "", Request{Op: OpWebRecoveryFile})
	if err != nil {
		return nil, err
	}
	return r.File, nil
}

// Restore gives a keystore its keys back from the recovery file and the code,
// protected as mode says: one that was never set up here (a new server), or
// one that is set up and cannot open (a lost passphrase, a TPM whose policy
// changed), for which file may be empty while the keystore has its bundles.
// The keystore refuses when it is open.
func (s *Service) Restore(ctx context.Context, c access.Caller, mode string, passphrase, code, file []byte) (PlatformStatus, error) {
	defer clear(passphrase)
	defer clear(code)
	defer clear(file) // it may carry the code
	if err := checkProtection(mode, passphrase); err != nil {
		return PlatformStatus{}, err
	}
	if len(bytes.TrimSpace(code)) == 0 || len(code) > maxSecret {
		return PlatformStatus{}, apperr.Invalid("code", "Enter the recovery code.")
	}
	if doc := bytes.TrimSpace(file); len(doc) == 0 || string(doc) == "null" {
		file = nil
	}
	if len(file) > maxRecoveryFile {
		return PlatformStatus{}, apperr.Invalid("file", "That file is too large to be a keystore recovery file.")
	}
	if len(file) > 0 {
		var head struct {
			Format string `json:"format"`
		}
		if err := json.Unmarshal(file, &head); err != nil || (head.Format != RecoveryFileFormat && head.Format != BundleFormat) {
			return PlatformStatus{}, apperr.Invalid("file", "That is not a keystore recovery file.")
		}
	}
	if _, err := s.console(ctx, c, ActionRestore, "", Request{Op: OpWebRestore, Mode: mode, Passphrase: passphrase, Code: code, File: file}); err != nil {
		return PlatformStatus{}, err
	}
	// A restored escrow may be older than a device's protector, or wrapped by
	// a KEK version the file did not bring back: check every record again.
	if _, err := s.startRecheck(ctx, c.Actor.Label, "restore"); err != nil {
		s.warn("starting the escrow re-check after a restore", err)
	}
	return s.Platform(ctx, c)
}

// RestoreLost brings back KEK versions a partial restore left out, into the
// open keystore, from a recovery file and the recovery code. The file goes to
// the keystore over its socket and is never written by the server.
func (s *Service) RestoreLost(ctx context.Context, c access.Caller, code, file []byte) (PlatformStatus, error) {
	defer clear(code)
	defer clear(file)
	if len(bytes.TrimSpace(code)) == 0 || len(code) > maxSecret {
		return PlatformStatus{}, apperr.Invalid("code", "Enter the recovery code.")
	}
	if len(file) == 0 || len(file) > maxRecoveryFile {
		return PlatformStatus{}, apperr.Invalid("file", "Choose the keystore's recovery file.")
	}
	var head struct {
		Format string `json:"format"`
	}
	if err := json.Unmarshal(file, &head); err != nil || head.Format != RecoveryFileFormat {
		return PlatformStatus{}, apperr.Invalid("file", "That is not a keystore recovery file.")
	}
	if _, err := s.console(ctx, c, ActionRestoreLost, "", Request{Op: OpWebRestoreLost, Code: code, File: file}); err != nil {
		return PlatformStatus{}, err
	}
	if _, err := s.startRecheck(ctx, c.Actor.Label, "restore"); err != nil {
		s.warn("starting the escrow re-check after a restore", err)
	}
	return s.Platform(ctx, c)
}

// ChangeProtection seals the keystore's key versions again under another
// protection, with no restore: "tpm", "passphrase" (with a new passphrase) or
// "file". A keystore protected by a passphrase needs it as current. The keys
// are never shown or sent; the keystore does the work and must be open.
func (s *Service) ChangeProtection(ctx context.Context, c access.Caller, mode string, passphrase, current []byte) (PlatformStatus, error) {
	defer clear(passphrase)
	defer clear(current)
	if err := checkProtection(mode, passphrase); err != nil {
		return PlatformStatus{}, err
	}
	if len(current) > maxSecret {
		return PlatformStatus{}, apperr.Invalid("current", "That is not the current passphrase.")
	}
	if _, err := s.console(ctx, c, ActionChangeProtection, "current", Request{Op: OpWebChangeProtection, Mode: mode, Passphrase: passphrase, Current: current}); err != nil {
		return PlatformStatus{}, err
	}
	return s.Platform(ctx, c)
}

// StartOver makes a keystore whose recovery was never proved uninitialised
// again. The keystore refuses once it may hold keys.
func (s *Service) StartOver(ctx context.Context, c access.Caller) (PlatformStatus, error) {
	if _, err := s.console(ctx, c, ActionStartOver, "", Request{Op: OpWebReset}); err != nil {
		return PlatformStatus{}, err
	}
	return s.Platform(ctx, c)
}

// NewKEKVersion makes the next KEK version. It is pending, and the older one
// stays in use, until its recovery is verified.
func (s *Service) NewKEKVersion(ctx context.Context, c access.Caller) (int, error) {
	r, err := s.console(ctx, c, ActionNewVersion, "", Request{Op: OpWebNewVersion})
	if err != nil {
		return 0, err
	}
	return r.Version, nil
}
