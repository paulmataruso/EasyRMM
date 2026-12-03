package host

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"

	"github.com/paulmataruso/easyrmm/updater/internal/release"
)

// The console's upgrade, rollback and check requests (ADR-0052, feature 4b).
// A request is `{"id", "action", "version", "by"}`. The updater reports what
// became of it in request.json of the status directory: waiting, refused
// (with the reason) or done (the attempt, if one began, is in status.json).

// The actions a console request names.
const (
	ActionUpgrade  = "upgrade"
	ActionRollback = "rollback"
	// ActionCheck looks at the channel again, for the console's list.
	ActionCheck = "check"
)

// RequestFile is the status directory's report on the last console request.
const RequestFile = "request.json"

// Request states.
const (
	RequestWaiting = "waiting"
	RequestRefused = "refused"
	RequestDone    = "done"
)

// upgradeInterval is how soon after an upgrade began another may be asked
// for by the console; a rollback or a refused request is not limited.
const upgradeInterval = time.Hour

// ConsoleRequest is what the console files.
type ConsoleRequest struct {
	ID      string `json:"id"`
	Action  string `json:"action"`
	Version string `json:"version,omitempty"`
	By      string `json:"by"`
}

// RequestReport is request.json.
type RequestReport struct {
	ID      string    `json:"id"`
	Action  string    `json:"action"`
	Version string    `json:"version,omitempty"`
	By      string    `json:"by"`
	State   string    `json:"state"`
	Reason  string    `json:"reason,omitempty"`
	At      time.Time `json:"at"`
}

// cleanBy makes the name the console gave safe for a status and a log.
func cleanBy(s string) string {
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, s)
	if r := []rune(s); len(r) > 100 {
		s = string(r[:100])
	}
	if s = strings.TrimSpace(s); s == "" {
		return "the console"
	}
	return s
}

func (c *ConsoleRequest) validate() error {
	switch {
	case !requestIDRE.MatchString(c.ID):
		return errors.New("the request has no valid id")
	case c.Action == ActionUpgrade && c.Version == "":
		return errors.New("an upgrade names the version it goes to")
	case c.Action != ActionUpgrade && c.Version != "":
		return fmt.Errorf("a %s names no version", c.Action)
	}
	if c.Action == ActionUpgrade {
		if _, err := release.ParseVersion(c.Version); err != nil {
			return err
		}
	}
	return nil
}

func (u *Updater) report(d StatusDir, c ConsoleRequest, state, reason string) {
	r := RequestReport{ID: c.ID, Action: c.Action, Version: c.Version, By: c.By, State: state, Reason: reason, At: u.now()}
	if err := d.writeJSON(RequestFile, r); err != nil {
		u.Log.Error("could not report on a request", "request", c.ID, "error", err)
	}
}

// How often a request waiting for an attempt looks at the lock, and for how
// long it waits at most (an upgrade's longest wait is its start timeout).
const (
	lockPoll    = 5 * time.Second
	lockWaitMax = 3 * time.Hour
)

// waitForLock returns once no attempt holds the lock, or says why not.
func (u *Updater) waitForLock(ctx context.Context) error {
	poll := lockPoll
	if u.lockPoll > 0 {
		poll = u.lockPoll
	}
	deadline := u.now().Add(lockWaitMax)
	for {
		unlock, err := u.lock()
		if err == nil {
			unlock()
			return nil
		}
		if !errors.Is(err, errLockHeld) {
			return err
		}
		if !u.now().Before(deadline) {
			return errors.New("another attempt kept the updater busy for " + lockWaitMax.String())
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(poll):
		}
	}
}

// errLockHeld is lock's answer while an attempt runs.
var errLockHeld = errors.New("the updater's lock is held: another attempt runs, or setup.sh (easyrmm-updater status)")

func (u *Updater) handleConsoleRequest(ctx context.Context, data []byte, consume func()) error {
	var c ConsoleRequest
	if err := json.Unmarshal(data, &c); err != nil {
		return err
	}
	c.By = cleanBy(c.By)
	d, err := u.openDeployment()
	if err != nil {
		return err
	}
	sd := statusDirOf(d.dataRoot)
	if err := c.validate(); err != nil {
		consume()
		u.Log.Warn("refused a request of the console", "action", c.Action, "why", err)
		if requestIDRE.MatchString(c.ID) {
			u.report(sd, c, RequestRefused, err.Error())
		}
		return nil
	}
	if c.Action == ActionCheck {
		consume()
		if err := u.RefreshReleases(ctx); err != nil {
			u.report(sd, c, RequestRefused, err.Error())
			return nil
		}
		u.report(sd, c, RequestDone, "")
		return nil
	}
	u.report(sd, c, RequestWaiting, "")
	if err := u.waitForLock(ctx); err != nil {
		if ctx.Err() != nil {
			// Stopped, not refused: the request stays, and the path
			// unit runs the updater again.
			return ctx.Err()
		}
		consume()
		u.report(sd, c, RequestRefused, err.Error())
		return nil
	}
	consume()
	st, err := loadState(u.StateDir)
	if err != nil {
		u.report(sd, c, RequestRefused, err.Error())
		return nil
	}
	before := attemptID(st)
	var runErr error
	switch c.Action {
	case ActionUpgrade:
		// An attempt refused at its check changed nothing and does not count.
		if a := st.Attempt; a != nil && a.Action == ActionUpgrade && u.now().Sub(a.Started) < upgradeInterval && !(a.Result == ResultFailed && a.Step == StepCheck) {
			u.report(sd, c, RequestRefused, "An upgrade began at "+a.Started.Format(time.RFC3339)+"; the console asks for at most one an hour. Try again after "+a.Started.Add(upgradeInterval).Format("15:04")+" UTC.")
			return nil
		}
		v, _ := release.ParseVersion(c.Version)
		runErr = u.Upgrade(ctx, Request{Version: v, By: "the console, for " + c.By})
	default:
		runErr = u.Rollback(ctx, "the console, for "+c.By, false, false)
	}
	st, err = loadState(u.StateDir)
	if err == nil && attemptID(st) != before {
		// An attempt ran: status.json carries how it went.
		u.report(sd, c, RequestDone, "")
		if c.Action == ActionUpgrade {
			if err := u.RefreshReleases(context.WithoutCancel(ctx)); err != nil {
				u.Log.Warn("could not look at the channel after the upgrade", "error", err)
			}
		}
		return nil
	}
	reason := "Nothing was done."
	if runErr != nil {
		reason = runErr.Error()
	}
	u.report(sd, c, RequestRefused, reason)
	return nil
}

func attemptID(st *State) string {
	if st.Attempt == nil {
		return ""
	}
	return st.Attempt.ID
}

// writeJSON writes a status file whole, as the server reads it.
func (d StatusDir) writeJSON(name string, v any) error {
	if err := d.ensure(); err != nil {
		return err
	}
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(d.path(name), append(data, '\n'), 0o644)
}

// readReleases reads releases.json, nil when there is none.
func (d StatusDir) readReleases() *Releases {
	data, err := readOwnFile(d.path(ReleasesFile), 4<<20)
	if err != nil {
		return nil
	}
	var r Releases
	if json.Unmarshal(data, &r) != nil {
		return nil
	}
	return &r
}
