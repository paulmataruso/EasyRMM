// Package tamper is the Windows agent's tamper protection (ADR-0116): what the
// server's heartbeat says about it, the stored verifier of the organization's
// uninstall code, and the manager that keeps the services and the Programs &
// Features flag as the policy wants. The enforcement itself is Windows only
// (platform_windows.go); everywhere else the package holds nothing.
package tamper

import (
	"bytes"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/crypto/argon2"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// File is the stored policy in the agent's protected state folder; AuthFile
// is the short-lived note that an uninstall code was accepted.
const (
	File     = "tamper.json"
	AuthFile = "tamper-authorized"
)

// AuthValid is how long an accepted uninstall code stays good for the
// teardown that follows it (the MSI runs the check, then the removal).
const AuthValid = 15 * time.Minute

// The argon2id cost the server derives the verifier with, as
// agentproto.TamperParams names it.
const (
	argonTime    = 1
	argonMemory  = 64 * 1024
	argonThreads = 4
	argonKeyLen  = 32
)

// Verification failures.
var (
	ErrNoCode    = errors.New("an uninstall code is required: run the command again with --code <code> (the organization's uninstall code, from the EasyRMM console)")
	ErrWrongCode = errors.New("the uninstall code is not correct")
	ErrParams    = errors.New("the uninstall code's cost parameters are not ones this agent knows; update the agent")
)

// Policy is what the agent keeps of the heartbeat's TamperProtection.
type Policy struct {
	Enabled       bool   `json:"enabled"`
	UninstallHash string `json:"uninstallHash,omitempty"`
	Salt          string `json:"salt,omitempty"`
	Params        string `json:"params,omitempty"`
	// Applied is true once the protection was put in place on this
	// computer: from then on a change found is a change by hand.
	Applied bool `json:"applied,omitempty"`
}

// FromProto is the stored form of what the server sent; nil for nil.
func FromProto(p *agentproto.TamperProtection) *Policy {
	if p == nil {
		return nil
	}
	return &Policy{Enabled: p.Enabled, UninstallHash: p.UninstallHash, Salt: p.Salt, Params: p.Params}
}

// same reports whether two policies say the same thing (Applied is ours).
func (p Policy) same(o Policy) bool {
	p.Applied, o.Applied = false, false
	return p == o
}

// Gated reports whether a local uninstall needs the code: protection is on
// and a verifier is held.
func (p *Policy) Gated() bool {
	return p != nil && p.Enabled && p.UninstallHash != "" && p.Salt != ""
}

// Load reads the stored policy, nil when there is none or it is damaged (no
// verifier is then held, and nothing is gated).
func Load(dir string) *Policy {
	b, err := os.ReadFile(filepath.Join(dir, File)) //nolint:gosec // the agent's own state folder
	if err != nil {
		return nil
	}
	var p Policy
	if json.Unmarshal(b, &p) != nil {
		return nil
	}
	return &p
}

// Save stores the policy: 0600, in the state folder, which only SYSTEM and
// Administrators can open.
func Save(dir string, p Policy) error {
	b, err := json.Marshal(p)
	if err != nil {
		return err
	}
	return writeAtomic(filepath.Join(dir, File), append(b, '\n'))
}

// Clear deletes the stored policy and any acceptance note; absent is fine.
func Clear(dir string) error {
	var errs []error
	for _, n := range []string{File, AuthFile} {
		if err := os.Remove(filepath.Join(dir, n)); err != nil && !errors.Is(err, fs.ErrNotExist) {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

func writeAtomic(path string, b []byte) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

// Hash is the verifier of code under salt: base64 of the argon2id key.
func Hash(code string, salt []byte) string {
	return base64.StdEncoding.EncodeToString(argon2.IDKey([]byte(code), salt, argonTime, argonMemory, argonThreads, argonKeyLen))
}

// Verify checks code against the stored verifier, offline.
func (p Policy) Verify(code string) error {
	if p.Params != agentproto.TamperParams {
		return ErrParams
	}
	if code == "" {
		return ErrNoCode
	}
	salt, err := base64.StdEncoding.DecodeString(p.Salt)
	if err != nil || len(salt) == 0 {
		return fmt.Errorf("the stored salt is damaged: %w", ErrParams)
	}
	if subtle.ConstantTimeCompare([]byte(Hash(code, salt)), []byte(p.UninstallHash)) != 1 {
		return ErrWrongCode
	}
	return nil
}

// Authorize records that a correct code was just accepted.
func Authorize(dir string, now time.Time) error {
	return writeAtomic(filepath.Join(dir, AuthFile), []byte(now.UTC().Format(time.RFC3339)+"\n"))
}

// Authorized reports whether a code was accepted within AuthValid.
func Authorized(dir string, now time.Time) bool {
	b, err := os.ReadFile(filepath.Join(dir, AuthFile)) //nolint:gosec // the agent's own state folder
	if err != nil {
		return false
	}
	at, err := time.Parse(time.RFC3339, string(bytes.TrimSpace(b)))
	if err != nil {
		return false
	}
	return now.Sub(at) < AuthValid && !at.After(now.Add(time.Minute))
}

// ConsumeAuthorization is Authorized, and uses the note up.
func ConsumeAuthorization(dir string, now time.Time) bool {
	ok := Authorized(dir, now)
	_ = os.Remove(filepath.Join(dir, AuthFile))
	return ok
}
