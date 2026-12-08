//go:build windows

package hvrelay

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"

	"github.com/google/uuid"
)

// scriptOutput is the script's one line of JSON. It never holds a password.
type scriptOutput struct {
	Ok      bool     `json:"ok"`
	Code    string   `json:"code"`
	Removed []string `json:"removed"`
}

// codeFor maps a code the script reports to a refusal the console shows. Anything the script did not name is account_refused.
func codeFor(s string) *Refusal {
	switch s {
	case "account_dc", "account_denied_network", "account_no_grant", "account_refused":
		return refuse(s)
	}
	return refuse("account_refused")
}

// WindowsAccounts runs account.ps1 in Windows PowerShell as the agent's account (SYSTEM).
type WindowsAccounts struct{}

// NewWindowsAccounts returns the account maker of this computer.
func NewWindowsAccounts() Accounts { return WindowsAccounts{} }

func (WindowsAccounts) run(ctx context.Context, in scriptInput, pw []byte) (scriptOutput, error) {
	ctx, cancel := context.WithTimeout(ctx, scriptWait)
	defer cancel()
	root := os.Getenv("SystemRoot")
	if root == "" {
		root = `C:\Windows`
	}
	ps := filepath.Join(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	cmd := exec.CommandContext(ctx, ps, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encodeScript(accountScript)) //nolint:gosec // fixed binary, fixed script
	cmd.Env = append(os.Environ(), "PSModulePath="+filepath.Join(root, `System32\WindowsPowerShell\v1.0\Modules`))
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	stdin := scriptStdin(in, pw)
	defer func() {
		for i := range stdin {
			stdin[i] = 0
		}
	}()
	cmd.Stdin = bytes.NewReader(stdin)
	var out bytes.Buffer
	cmd.Stdout = &limitedWriter{w: &out, n: 64 << 10}
	// Windows PowerShell's own messages are never read: only the script's one line of JSON is.
	if err := cmd.Run(); err != nil {
		return scriptOutput{}, errors.New("the account script failed")
	}
	var o scriptOutput
	if err := json.Unmarshal(bytes.TrimSpace(out.Bytes()), &o); err != nil {
		return scriptOutput{}, errors.New("the account script gave no answer")
	}
	return o, nil
}

// Create makes the account and its grant.
func (a WindowsAccounts) Create(ctx context.Context, r CreateRequest) *Refusal {
	g, err := uuid.Parse(trimBraces(r.VMID))
	if err != nil || !ValidAccountName(r.User) {
		return refuse("account_refused")
	}
	o, err := a.run(ctx, scriptInput{Op: "create", User: r.User, VMID: g.String(), Expires: expiryText(r.Expires)}, r.Password)
	if err != nil {
		return refuse("account_refused")
	}
	if !o.Ok {
		return codeFor(o.Code)
	}
	return nil
}

// Remove revokes and deletes the account.
func (a WindowsAccounts) Remove(ctx context.Context, user, vmID string) error {
	if !ValidAccountName(user) {
		return errors.New("not an account of this agent")
	}
	in := scriptInput{Op: "remove", User: user}
	if vmID != "" {
		g, err := uuid.Parse(trimBraces(vmID))
		if err != nil {
			return errors.New("not a VM ID")
		}
		in.VMID = g.String()
	}
	o, err := a.run(ctx, in, nil)
	if err != nil {
		return err
	}
	if !o.Ok {
		return errors.New("the account was not removed")
	}
	return nil
}

// Sweep removes the accounts the rule names.
func (a WindowsAccounts) Sweep(ctx context.Context, all bool, keep []string) ([]string, error) {
	o, err := a.run(ctx, scriptInput{Op: "sweep", All: all, Keep: keep}, nil)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, n := range o.Removed {
		if ValidAccountName(n) {
			out = append(out, n)
		}
	}
	return out, nil
}
