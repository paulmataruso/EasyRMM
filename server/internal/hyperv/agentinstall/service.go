// Package agentinstall is the server's half of the one-click "Install EasyRMM agent" of a Hyper-V virtual machine (ADR-0104, plan
// section 7): who may start one, the token it enrolls with, the host's journaled operation that puts the installer in the guest, the
// watcher that follows it, the hook that finds it when the computer enrolls, and the link between the virtual machine and that computer.
//
// The rules it keeps:
//   - The install needs a network path from the VM to the server, and says so first. It is never an offline mode.
//   - One open install per (organization, VM): the partial unique index is the guard, the in-guest names carry the install ID.
//   - A check with the guest account comes first, and an install starts only from a green check of this VM made in the last five minutes:
//     the token is minted after it and before anything is written in the guest.
//   - The computer enrolls into the host's organization only: the site is chosen from the host organization's sites where the operator
//     holds enrollment.manage, and again in the enrollment hook the token's organization must be the host's.
//   - The token is one use, one hour, and never kept: no row, job record, log, audit entry or answer holds it. It is revoked whenever the
//     install ends in any way, and by the reaper when an install stays pending for two minutes (the server died after minting it).
//   - The link written at enrollment is "install_token_unconfirmed". It becomes confirmed only when the computer's serial number or a
//     MAC matches the VM's, and a contradiction is "enrolled_unverified", shown as a proposal, with nothing revoked.
//   - Everything a guest wrote is untrusted: the progress is matched against a fixed list, and a code is kept only in the allowed form.
package agentinstall

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Timing, from the plan (section 7).
const (
	// PendingReap is how long an install may stay pending: the server died after minting the token and before starting the job.
	PendingReap = time.Duration(hvaccess.LimitInstallPendingReapSeconds) * time.Second
	// StartingLimit is how long the start job may take (its wait and its timeout) before it is judged lost.
	StartingLimit = 5 * time.Minute
	// UnknownProgressLimit is how long an install without progress waits for the enrollment.
	UnknownProgressLimit = 10 * time.Minute
	// InstallingLimit is the longest an install waits for the enrollment, whatever the progress says (the guest's task stops after 30 minutes).
	InstallingLimit = 35 * time.Minute
	// ConfirmWindow is how long after the enrollment the link waits for the serial number or a MAC to show.
	ConfirmWindow = 10 * time.Minute
	// OnlineWithin is how recently an agent must have been heard for its computer to count as online.
	OnlineWithin = 3 * time.Minute
	// CheckFresh is how recent a green check must be for an install to start from it.
	CheckFresh = 5 * time.Minute
	// PollEvery is how often the watcher looks at the open installs and reads the guest's progress.
	PollEvery = 15 * time.Second
	// PurgeAfter is how long an ended install is kept.
	PurgeAfter = time.Duration(hvaccess.LimitPurgeDays) * 24 * time.Hour
)

// The actions this package starts (the module's names).
const (
	actionProbe     = "hyperv." + hvaccess.ActionVMAgentProbe
	actionPreflight = "hyperv." + hvaccess.ActionVMAgentPreflight
	actionStart     = "hyperv." + hvaccess.ActionVMAgentInstallStart
	actionStatus    = "hyperv." + hvaccess.ActionVMAgentInstallStatus
	actionCleanup   = "hyperv." + hvaccess.ActionVMAgentInstallCleanup

	// The Linux guest's actions: native, in the host's agent (agent/hvssh), over SSH.
	actionSSHProbe     = "hyperv." + hvaccess.ActionVMAgentSSHProbe
	actionSSHPreflight = "hyperv." + hvaccess.ActionVMAgentSSHPreflight
	actionSSHStart     = "hyperv." + hvaccess.ActionVMAgentInstallSSHStart
	actionSSHCleanup   = "hyperv." + hvaccess.ActionVMAgentSSHCleanup
)

// Jobs starts the host's module actions and reads their results. The wiring adapts jobs.Service.RunWinmod and ReadWinmodResult.
type Jobs interface {
	// Run starts an action as the caller (so the action's permission, step-up and audit are the caller's own) and returns the run to follow.
	// confirm is the typed confirmation of a destructive action.
	Run(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage, confirm string) (run uuid.UUID, err error)
	// Result reads a run's result as the caller. Done is false until the run reported one.
	Result(ctx context.Context, c access.Caller, run uuid.UUID) (RunResult, error)
}

// RunResult is a run's typed result.
type RunResult struct {
	Device     uuid.UUID
	Action     string
	Done       bool
	OK         bool
	FinishedAt *time.Time
	Data       json.RawMessage
	// Code is the refusal's code when the script refused or the run failed.
	Code string
}

// Tokens makes the install's enrollment token (agents.Service.CreateInstallToken).
type Tokens interface {
	CreateInstallToken(ctx context.Context, c access.Caller, siteID uuid.UUID, name string, life time.Duration) (id uuid.UUID, secret string, err error)
}

// Address is a server address a guest may install from, with the key pin of its certificate when the server's own authority made it.
type Address struct {
	URL string `json:"url"`
	// KeyPin is the pin a Windows guest checks (hex); CurlPin is the pin a Linux guest's curl checks (sha256//...).
	KeyPin  string `json:"-"`
	CurlPin string `json:"-"`
}

// Service keeps the installs.
type Service struct {
	db     *database.DB
	audit  *audit.Logger
	jobs   Jobs
	tokens Tokens
	log    *slog.Logger
	now    func() time.Time

	// poll is how often the watcher looks (PollEvery; a test makes it short).
	poll time.Duration

	mu        sync.Mutex
	resolver  Resolver
	ad        ADAccounts
	addresses func() []Address
	// reach lists the other addresses the installed agents will use (EasyPatch's, MeshCentral's): the check tries each from the guest.
	reach func(ctx context.Context) []string
	asked map[uuid.UUID]time.Time
}

// New builds the service. Every dependency is required.
func New(db *database.DB, auditLog *audit.Logger, jobs Jobs, tokens Tokens, log *slog.Logger) (*Service, error) {
	switch {
	case db == nil || auditLog == nil || jobs == nil || tokens == nil:
		return nil, errors.New("agentinstall: a dependency is missing")
	case log == nil:
		log = slog.Default()
	}
	return &Service{db: db, audit: auditLog, jobs: jobs, tokens: tokens, log: log, now: time.Now, poll: PollEvery, asked: map[uuid.UUID]time.Time{}}, nil
}

// SetAddresses gives the service the addresses a guest may be told to install from, the first being the default. Until it is set there is
// none, and no install can start.
func (s *Service) SetAddresses(f func() []Address) {
	s.mu.Lock()
	s.addresses = f
	s.mu.Unlock()
}

// SetReach gives the service the origins, besides the server address the operator picks, that the agents it installs will use: the patching
// engine's public address and MeshCentral's. The check tries every one from inside the guest, so an install is refused up front for a guest
// that cannot resolve or reach a name the agents will need later (the rc.33 proof: the EasyPatch agent failed on a name the guest could not look up).
func (s *Service) SetReach(f func(ctx context.Context) []string) {
	s.mu.Lock()
	s.reach = f
	s.mu.Unlock()
}

// maxAlso is how many other origins a check carries.
const maxAlso = 4

// alsoURLs are the other origins the check tries, as the guest's scripts take them: space-separated, https, host and port only, without
// the server address itself and without repeats.
func (s *Service) alsoURLs(ctx context.Context, chosen string) string {
	s.mu.Lock()
	f := s.reach
	s.mu.Unlock()
	if f == nil {
		return ""
	}
	var out []string
	seen := map[string]bool{strings.ToLower(chosen): true}
	for _, raw := range f(ctx) {
		u, err := url.Parse(strings.TrimSpace(raw))
		if err != nil || u.Scheme != "https" || u.Host == "" {
			continue
		}
		o := "https://" + strings.ToLower(u.Host)
		if seen[o] || !validServerURL.MatchString(o) || len(out) >= maxAlso {
			continue
		}
		seen[o] = true
		out = append(out, o)
	}
	return strings.Join(out, " ")
}

func (s *Service) listAddresses() []Address {
	s.mu.Lock()
	f := s.addresses
	s.mu.Unlock()
	if f == nil {
		return nil
	}
	var out []Address
	for _, a := range f() {
		if validServerURL.MatchString(a.URL) {
			out = append(out, a)
		}
	}
	return out
}

// validServerURL is what the guest's scripts accept as a server address, and so what this package sends.
var validServerURL = regexp.MustCompile(`^https://[A-Za-z0-9.\-\[\]:]{1,253}$`)

// failureCode is the form a code is kept in (the table's check).
var failureCode = regexp.MustCompile(`^[a-z][a-z0-9_]{0,39}$`)

// steps are the progress names a guest may report (the guest's fixed list); anything else is unknown.
var steps = []string{"folder", "cleanup_task", "script", "install_task", "token", "start", "reading_token", "downloading", "installing", "installed", "failed"}

func knownStep(s string) bool {
	for _, x := range steps {
		if x == s {
			return true
		}
	}
	return false
}

// openStates are the states that hold the VM (the partial unique index's condition, and hvaccess.InstallOpenStates).
var openStates = hvaccess.InstallOpenStates

func isOpen(state string) bool {
	for _, s := range openStates {
		if s == state {
			return true
		}
	}
	return false
}

// refusal is a contract refusal code as a conflict, with the contract's sentence.
func refusal(code string) error {
	if msg, ok := hvaccess.Refusals[code]; ok {
		return apperr.Conflict(code, msg)
	}
	return apperr.Conflict(code, "The install could not be started.")
}

func refusalWith(code string, fields map[string]string) error {
	e := refusal(code)
	if ae, ok := apperr.As(e); ok {
		ae.Fields = fields
	}
	return e
}

// cleanText keeps untrusted text short and free of control characters (plan section 8.5).
func cleanText(s string, n int) string {
	var b strings.Builder
	count := 0
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			continue
		}
		if count++; count > n {
			break
		}
		b.WriteRune(r)
	}
	return b.String()
}

// normGUID returns a VM ID in the lower-case canonical form, accepting the braces Hyper-V tools print.
func normGUID(s string) (string, bool) {
	s = strings.TrimSpace(s)
	if strings.HasPrefix(s, "{") && strings.HasSuffix(s, "}") {
		s = s[1 : len(s)-1]
	}
	if len(s) != 36 {
		return "", false
	}
	u, err := uuid.Parse(s)
	if err != nil {
		return "", false
	}
	return u.String(), true
}

// codeOf is the code of an error that carries one, in the allowed form, or the fallback.
func codeOf(err error, fallback string) string {
	if ae, ok := apperr.As(err); ok && failureCode.MatchString(ae.Code) {
		return ae.Code
	}
	return fallback
}
