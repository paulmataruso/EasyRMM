package jobs

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// KillGrace is how long a script has between SIGTERM and SIGKILL. Windows
// has no SIGTERM for a script: it is stopped at once.
var KillGrace = 10 * time.Second

// Why a run was stopped.
var (
	errCanceled = errors.New("canceled")
	errStopping = errors.New("the agent stopped while the script ran")
)

// program is what a run starts: the program, what the run's result
// reports of it, read just before it starts (ADR-0064), and what the run's
// environment adds. release, where set, lets go of the files held open
// since their check, once the process is created or will not be.
type program struct {
	path    string
	info    agentproto.Interpreter
	env     []string
	release func()
}

// Execute runs a job's script in a private directory under workRoot and
// reports how it ended, with the program it started. Canceling ctx with
// cause errCanceled stops it as canceled; any other cancellation stops it
// as failed.
func Execute(ctx context.Context, p agentproto.JobPayload, workRoot string) agentproto.ResultRequest {
	if p.Executor == agentproto.ExecutorBuiltin {
		return executeBuiltin(ctx, p, workRoot)
	}
	res := agentproto.ResultRequest{StartedAt: time.Now().UTC()}
	fail := func(msg string) agentproto.ResultRequest {
		res.Status, res.Error, res.FinishedAt = agentproto.RunFailed, msg, time.Now().UTC()
		return res
	}
	prog, err := interpreter(p)
	if err != nil {
		return fail(sentence(err.Error()))
	}
	release := sync.OnceFunc(func() {
		if prog.release != nil {
			prog.release()
		}
	})
	defer release()
	if err := os.MkdirAll(workRoot, 0o700); err != nil {
		return fail("Could not prepare a working directory: " + err.Error())
	}
	dir, err := os.MkdirTemp(workRoot, "run-")
	if err != nil {
		return fail("Could not prepare a working directory: " + err.Error())
	}
	defer func() { _ = os.RemoveAll(dir) }()
	filesDir, inputsDir := filepath.Join(dir, filesFolder), filepath.Join(dir, inputsFolder)
	if err := os.MkdirAll(filesDir, 0o700); err != nil {
		return fail("Could not prepare a folder for files: " + err.Error())
	}
	if err := writeSupportFiles(dir, p.Files); err != nil {
		return fail(sentence(err.Error()))
	}
	if err := fetchInputs(ctx, fetcherFrom(ctx), p.RunID, inputsDir, p.Inputs); err != nil {
		if errors.Is(context.Cause(ctx), errCanceled) {
			res.Status, res.Error, res.FinishedAt = agentproto.RunCanceled, "Stopped on request.", time.Now().UTC()
			return res
		}
		return fail(sentence(err.Error()))
	}
	script, err := writeScript(dir, p.Shell, scriptBody(p))
	if err != nil {
		return fail("Could not write the script: " + err.Error())
	}
	stdout, stderr := newCapture(), newCapture()
	if fullOutputFrom(ctx) {
		stdout, stderr = newFullCapture(), newFullCapture()
	}
	// A signed job from the server (ADR-0017). Not CommandContext: stopping
	// is handled below, for everything the script started.
	cmd, err := command(prog.path, p.Shell, script, p.Args)
	if err != nil {
		return fail(err.Error())
	}
	cmd.Dir = dir
	cmd.Env = withEnv(withEnv(environment(p, dir), prog.env), runFolders(filesDir, inputsDir, len(p.Inputs) > 0))
	cmd.Stdout, cmd.Stderr = stdout, stderr
	if live := liveFrom(ctx); live != nil {
		cmd.Stdout, cmd.Stderr = io.MultiWriter(stdout, live), io.MultiWriter(stderr, live)
	}
	// Params go to the script's standard input and nowhere else: a pipe,
	// never the command line, the environment or a file (ADR-0073).
	if len(p.Params) > 0 {
		cmd.Stdin = bytes.NewReader(p.Params)
	}
	// Background children may hold the output open; stop waiting for them
	// soon after the script itself exits.
	cmd.WaitDelay = 5 * time.Second
	g, err := start(cmd)
	release()
	if err != nil {
		return fail("Could not start " + prog.path + ": " + err.Error())
	}
	defer g.release()
	res.Interpreter = &prog.info
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	timeout := time.NewTimer(time.Duration(p.TimeoutSeconds) * time.Second)
	defer timeout.Stop()

	var stopped error
	var waitErr error
	select {
	case waitErr = <-done:
	case <-timeout.C:
		stopped = context.DeadlineExceeded
	case <-ctx.Done():
		stopped = context.Cause(ctx)
	}
	if stopped != nil {
		g.terminate()
		select {
		case waitErr = <-done:
		case <-time.After(KillGrace):
			g.kill()
			waitErr = <-done
		}
	}
	res.FinishedAt = time.Now().UTC()
	res.Stdout, res.StdoutTruncated = stdout.Text()
	res.Stderr, res.StderrTruncated = stderr.Text()
	fitStreams(&res)
	switch {
	case errors.Is(stopped, context.DeadlineExceeded):
		res.Status = agentproto.RunTimedOut
		res.Error = fmt.Sprintf("Stopped after the %s timeout.", time.Duration(p.TimeoutSeconds)*time.Second)
		return res
	case errors.Is(stopped, errCanceled):
		res.Status, res.Error = agentproto.RunCanceled, "Stopped on request."
		return res
	case stopped != nil:
		res.Status, res.Error = agentproto.RunFailed, capitalize(errStopping.Error())+"."
		return res
	}
	var exitErr *exec.ExitError
	switch {
	case waitErr == nil:
		code := 0
		res.ExitCode, res.Status = &code, agentproto.RunSucceeded
	case errors.As(waitErr, &exitErr) && exitErr.ExitCode() >= 0:
		code := exitErr.ExitCode()
		res.ExitCode, res.Status = &code, agentproto.RunFailed
	case errors.As(waitErr, &exitErr):
		res.Status, res.Error = agentproto.RunFailed, "The script was killed: "+exitErr.String()+"."
	case errors.Is(waitErr, exec.ErrWaitDelay):
		code := cmd.ProcessState.ExitCode()
		res.ExitCode = &code
		res.Status = agentproto.RunFailed
		if code == 0 {
			res.Status = agentproto.RunSucceeded
		}
	default:
		res.Status, res.Error = agentproto.RunFailed, "Waiting for the script failed: "+waitErr.Error()
	}
	sendRunFiles(ctx, p.RunID, filesDir, &res)
	return res
}

// runFolders is what the script's environment names of its folders: the one
// it writes files to hand back and, when the run has inputs, the one they were
// fetched to.
func runFolders(filesDir, inputsDir string, inputs bool) []string {
	env := []string{"EASYRMM_JOB_FILES=" + filesDir}
	if inputs {
		env = append(env, "EASYRMM_JOB_INPUTS="+inputsDir)
	}
	return env
}

// sendRunFiles sends the files a script that succeeded left in its files
// folder, before its result is reported. A file that cannot be sent fails the
// run: the script's work is not complete until the server has what it made.
func sendRunFiles(ctx context.Context, runID, filesDir string, res *agentproto.ResultRequest) {
	u := uploaderFrom(ctx)
	if u == nil || res.Status != agentproto.RunSucceeded {
		return
	}
	uctx, cancel := context.WithTimeout(ctx, 10*time.Minute)
	defer cancel()
	problems := uploadFiles(uctx, u, runID, filesDir)
	if len(problems) == 0 {
		return
	}
	res.Status = agentproto.RunFailed
	res.Error = "The script finished, but its files were not all sent. " + problems[0]
	res.Stderr += strings.Join(problems, "\n") + "\n"
	fitStreams(res)
}

func capitalize(s string) string {
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + s[1:]
}

// sentence capitalizes s and ends it with a full stop.
func sentence(s string) string {
	s = capitalize(s)
	if !strings.HasSuffix(s, ".") {
		s += "."
	}
	return s
}

// withEnv sets variables in env, replacing any of the same name, whose case
// Windows ignores.
func withEnv(env, set []string) []string {
	if len(set) == 0 {
		return env
	}
	out := make([]string, 0, len(env)+len(set))
	for _, kv := range env {
		k, _, _ := strings.Cut(kv, "=")
		if !slices.ContainsFunc(set, func(s string) bool { n, _, _ := strings.Cut(s, "="); return strings.EqualFold(n, k) }) {
			out = append(out, kv)
		}
	}
	return append(out, set...)
}
