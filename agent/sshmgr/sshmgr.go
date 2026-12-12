// Package sshmgr is the agent's SSH manager for Linux computers (ADR-0102):
// native actions, run as agent code, that read and change sshd and the
// authorized_keys files of its users. Every action is one entry in a registry
// that the files of the package fill by init(), so a later slice adds actions
// without touching this file.
//
// Rules that hold for every action:
//   - A private key never appears in a result, a log line or an error. Public
//     keys and SHA-256 fingerprints may.
//   - A line of authorized_keys that does not parse is returned only as its
//     hash.
//   - Nothing is written under /etc from a read action. A change to sshd runs
//     only after the keep-or-revert library (internal/linuxrevert) has armed
//     it on the computer.
package sshmgr

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os/exec"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Accepts is the capability this build adds to its polls: the SSH manager
// runs on Linux only.
func Accepts() []string {
	if runtime.GOOS != "linux" {
		return nil
	}
	return []string{agentproto.CapNativeLinuxSSH}
}

// Output is what a command printed and how it ended.
type Output struct {
	Stdout string
	Stderr string
	Code   int
}

// Runner runs a program without a shell. The error is set only when the
// program could not be started (not for a non-zero exit).
type Runner func(ctx context.Context, name string, args ...string) (Output, error)

// Env is what an action needs from the computer. Tests replace the paths and
// the runner; the agent uses DefaultEnv.
type Env struct {
	// Etc is /etc.
	Etc string
	// RunDir is /run.
	RunDir string
	// ChangeDir is the keep-or-revert records folder.
	ChangeDir string
	// Sshd overrides the search for the sshd program (tests).
	Sshd string
	Run  Runner
	Now  func() time.Time
	// SELinux reports whether SELinux is enforcing (restorecon is needed).
	SELinux func() bool
}

// DefaultEnv is the real computer.
func DefaultEnv() *Env {
	return &Env{Etc: "/etc", RunDir: "/run", ChangeDir: "/var/lib/easyrmm-change", Run: ExecRunner, Now: time.Now, SELinux: selinuxEnforcing}
}

// ExecRunner runs a program with a fixed, minimal environment.
func ExecRunner(ctx context.Context, name string, args ...string) (Output, error) {
	cmd := exec.CommandContext(ctx, name, args...) //nolint:gosec // callers pass fixed program names and checked arguments
	cmd.Env = []string{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C", "LC_ALL=C"}
	var so, se bytes.Buffer
	cmd.Stdout, cmd.Stderr = &so, &se
	err := cmd.Run()
	out := Output{Stdout: so.String(), Stderr: se.String()}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		out.Code = ee.ExitCode()
		return out, nil
	}
	return out, err
}

// Error is a refusal or a failure with a short code the console maps to
// words. Its message never holds a secret.
type Error struct {
	Code string
	Msg  string
}

func (e *Error) Error() string { return e.Code + ": " + e.Msg }

// errAs gives the Error inside err, if any.
func errAs(err error) (*Error, bool) {
	var ae *Error
	ok := errors.As(err, &ae)
	return ae, ok
}

// Fail makes an Error.
func Fail(code, msg string) *Error { return &Error{Code: code, Msg: msg} }

// Handler is one action. raw is the whole parameter object, including
// "action"; a handler decodes it with Decode.
type Handler func(ctx context.Context, e *Env, raw json.RawMessage) (any, error)

var (
	regMu    sync.RWMutex
	registry = map[string]Handler{}
)

// Register adds an action. It is called from init(); a name used twice is a
// programming error.
func Register(name string, h Handler) {
	regMu.Lock()
	defer regMu.Unlock()
	if _, dup := registry[name]; dup {
		panic("sshmgr: action registered twice: " + name)
	}
	registry[name] = h
}

// Actions lists the registered action names.
func Actions() []string {
	regMu.RLock()
	defer regMu.RUnlock()
	out := make([]string, 0, len(registry))
	for n := range registry {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}

// Decode reads an action's parameters strictly: an unknown field is refused.
func Decode(raw json.RawMessage, v any) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		return Fail("bad_params", "The action's parameters are not valid.")
	}
	return nil
}

// Handle runs the action the parameters name and returns the result line.
func Handle(ctx context.Context, e *Env, params []byte) string {
	const ver = agentproto.NativeLinuxSSHVersion
	var head struct {
		Action string `json:"action"`
	}
	if err := json.Unmarshal(params, &head); err != nil || head.Action == "" {
		return agentproto.NativeResult(ver, nil, "bad_params", "The action's parameters are not valid.")
	}
	regMu.RLock()
	h, ok := registry[head.Action]
	regMu.RUnlock()
	if !ok {
		return agentproto.NativeResult(ver, nil, "unknown_action", "This agent does not have that SSH action.")
	}
	wired, err := fromWire(head.Action, params)
	if err != nil {
		if ae, ok := errAs(err); ok {
			return agentproto.NativeResult(ver, nil, ae.Code, ae.Msg)
		}
		return agentproto.NativeResult(ver, nil, "bad_params", "The action's parameters are not valid.")
	}
	data, err := h(ctx, e, wired)
	if err != nil {
		if ae, ok := errAs(err); ok {
			return agentproto.NativeResult(ver, nil, ae.Code, ae.Msg)
		}
		return agentproto.NativeResult(ver, nil, "internal", "The action failed.")
	}
	return agentproto.NativeResult(ver, toWire(e, head.Action, data), "", "")
}

// Native is the handler main registers for agentproto.NativeLinuxSSH. It is
// nil off Linux.
func Native() func(ctx context.Context, params []byte) string {
	if runtime.GOOS != "linux" {
		return nil
	}
	e := DefaultEnv()
	return func(ctx context.Context, params []byte) string { return Handle(ctx, e, params) }
}

// clean drops control characters and trims; used for anything echoed back.
func clean(s string, max int) string {
	var b strings.Builder
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			continue
		}
		b.WriteRune(r)
	}
	out := strings.TrimSpace(b.String())
	if len(out) > max {
		out = out[:max]
	}
	return out
}
