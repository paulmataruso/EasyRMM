package logconfig

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

// OwnerAnswer is the ownership reader's answer (ADR-0054, "Policy
// ownership") for one value: an owner (Result "owner"), none, or cannot
// tell, with the fixed reasons.
type OwnerAnswer struct {
	Result  string   `json:"result"`
	Owner   string   `json:"owner,omitempty"`
	Policy  string   `json:"policy,omitempty"`
	Value   string   `json:"value,omitempty"`
	Reasons []string `json:"reasons,omitempty"`
}

// OwnerRequest names what to ask about: registry values under HKLM and audit
// subcategories by GUID.
type OwnerRequest struct {
	Registry []OwnerRegistry `json:"registry,omitempty"`
	Audit    []string        `json:"audit,omitempty"`
}

// OwnerRegistry is one registry value asked about.
type OwnerRegistry struct {
	Path string `json:"path"`
	Name string `json:"name"`
}

// OwnerAnswers are the answers, each list in the request's order.
type OwnerAnswers struct {
	Registry []OwnerAnswer `json:"registry"`
	Audit    []OwnerAnswer `json:"audit"`
	Notes    []string      `json:"notes"`
}

// OwnerReader asks who owns the values. An error means "cannot tell" for all
// of them; they are then only checked, never written.
type OwnerReader func(ctx context.Context, req OwnerRequest) (OwnerAnswers, error)

// ErrReaderCannotRun is the reader's exit code 3: no administrator, or not
// Full Language Mode.
var ErrReaderCannotRun = errors.New("the ownership reader cannot run here (it needs an administrator and Full Language Mode)")

// PowerShellOwnerReader starts ADR-0054's reader, the one file the server
// also carries (internal/winpolicy), as a child process with the request in a
// file, and reads its one answer line.
func PowerShellOwnerReader(run Runner, powershell string) OwnerReader {
	return func(ctx context.Context, req OwnerRequest) (OwnerAnswers, error) {
		var none OwnerAnswers
		dir, err := os.MkdirTemp("", "easyrmm-winpolicy-")
		if err != nil {
			return none, err
		}
		defer os.RemoveAll(dir)
		script, reqFile := filepath.Join(dir, "query.ps1"), filepath.Join(dir, "request.json")
		b, err := json.Marshal(req)
		if err != nil {
			return none, err
		}
		if err := os.WriteFile(script, []byte(winpolicy.Query()), 0o600); err != nil {
			return none, err
		}
		if err := os.WriteFile(reqFile, b, 0o600); err != nil {
			return none, err
		}
		out, err := run(ctx, powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script, reqFile)
		if err != nil {
			var ee *exec.ExitError
			if errors.As(err, &ee) && ee.ExitCode() == 3 {
				return none, ErrReaderCannotRun
			}
			return none, fmt.Errorf("the ownership reader failed: %s", errText(out, err))
		}
		return parseOwnerAnswers(out, len(req.Registry), len(req.Audit))
	}
}

func parseOwnerAnswers(out string, nReg, nAudit int) (OwnerAnswers, error) {
	var a OwnerAnswers
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, winpolicy.QueryResultPrefix) {
			continue
		}
		if err := json.Unmarshal([]byte(strings.TrimPrefix(line, winpolicy.QueryResultPrefix)), &a); err != nil {
			return OwnerAnswers{}, fmt.Errorf("the ownership reader's answer is damaged: %w", err)
		}
		if len(a.Registry) != nReg || len(a.Audit) != nAudit {
			return OwnerAnswers{}, errors.New("the ownership reader answered for a different number of values than asked")
		}
		return a, nil
	}
	return OwnerAnswers{}, errors.New("the ownership reader gave no answer")
}

// guidAsked is a GUID in the form the reader's request takes: lower case,
// without braces.
func guidAsked(g string) string { return strings.ToLower(strings.Trim(g, "{}")) }

// text is a reader answer in words for the console.
func (a OwnerAnswer) text() string {
	switch a.Result {
	case winpolicy.ResultOwner:
		s := a.Owner
		if a.Policy != "" {
			s += " (" + a.Policy + ")"
		}
		if a.Value != "" {
			s += " holds it at " + a.Value
		}
		return s
	case winpolicy.ResultCannotTell:
		return "cannot tell who owns it: " + strings.Join(a.Reasons, ", ")
	}
	return "no owner"
}
