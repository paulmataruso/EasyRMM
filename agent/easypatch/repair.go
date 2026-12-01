package easypatch

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Repairing the EasyPatch agent in place (ADR-0069, Part R). A repair keeps
// the agent's enrollment: it restarts the agent's service, or puts its
// program and service back. Where the version installed is offered, that
// package is reinstalled over it. Where the program is gone, or the patching
// engine no longer hosts its version (every release of the engine carries
// its own version's packages only), the package offered is installed as an
// install installs it, with the engine's address and without a token. It
// never enrolls (Enroll), which would make a new endpoint: the identity the
// agent kept on the device is the one it runs with again, and a repair that
// finds none says so.

// Service names of the EasyPatch agent.
const (
	// WindowsService is the EasyPatch agent's Windows service.
	WindowsService = "EasyPatchAgent"
	// LinuxUnit is its systemd unit.
	LinuxUnit = "easypatch-agent.service"
)

// Accepts lists what this build's repair of the EasyPatch agent takes
// beyond the first form of the instruction (HeartbeatRequest.Accepts): none
// on a platform it does not repair on.
func Accepts() []string {
	if _, ok := platform().(Reinstaller); !ok {
		return nil
	}
	return []string{agentproto.CapRepairPutBack}
}

// ErrNotListed is what Reinstall fails with where the package manager lists
// no installed package to reinstall, whatever is left of the program on
// disk. An update of the agent that a restart of the computer cut short
// leaves that on Windows: the old version is taken out of Windows
// Installer's list and its service removed before the new one goes in.
var ErrNotListed = errors.New("the package manager does not list the EasyPatch agent as installed")

// Services restarts the EasyPatch agent's service.
type Services interface {
	// Restart restarts a service, or starts it when it is stopped.
	Restart(ctx context.Context, name string) error
}

// Reinstaller is the platform's side of a repair; tests replace it, as they
// do System. A System that is also a Reinstaller is used for repairs.
type Reinstaller interface {
	// Service names the EasyPatch agent's service or unit.
	Service() string
	// Reinstall puts the downloaded package of the installed version back:
	// msiexec /fa, apt-get install --reinstall or dnf reinstall. It fails
	// where the package manager knows no such package to reinstall, with
	// ErrNotListed where it can tell.
	Reinstall(ctx context.Context, pkg agentproto.EasyPatchPackage, file string) error
}

func (i *Installer) reinstaller() (System, Reinstaller, error) {
	sys := i.System
	if sys == nil {
		sys = platform()
	}
	r, ok := sys.(Reinstaller)
	if !ok {
		return nil, nil, errors.New("this device cannot repair the EasyPatch agent")
	}
	return sys, r, nil
}

// claimRepair takes the right to repair, which an install or another repair
// holds while it runs.
func (i *Installer) claimRepair() error {
	i.mu.Lock()
	defer i.mu.Unlock()
	if i.busy != "" || i.repairing {
		return errors.New("the EasyRMM agent is installing or repairing the EasyPatch agent already")
	}
	i.repairing = true
	return nil
}

func (i *Installer) releaseRepair() {
	i.mu.Lock()
	i.repairing = false
	i.mu.Unlock()
}

// Restart restarts the EasyPatch agent's service.
func (i *Installer) Restart(ctx context.Context) error {
	_, r, err := i.reinstaller()
	if err != nil {
		return err
	}
	if i.Services == nil {
		return errors.New("this device has no service manager the EasyRMM agent can use")
	}
	if i.Present != nil && i.Present(ctx) == nil {
		return errors.New("the EasyPatch agent is not installed on this device: it needs a repair, not a restart")
	}
	if err := i.Services.Restart(ctx, r.Service()); err != nil {
		return fmt.Errorf("restarting the EasyPatch agent's service: %w", err)
	}
	return nil
}

// pick chooses the package a repair uses. update says it is of a later
// version than the one installed, which is installed and not reinstalled.
// have is the version installed, "" when the program is gone. An older
// version is never chosen, and a later one only where the instruction
// names the patching engine (ServerURL), which its installer records.
func pick(r *agentproto.RepairEasyPatch, have string, formats []string) (pkg agentproto.EasyPatchPackage, update bool, err error) {
	var same, later []agentproto.EasyPatchPackage
	for _, p := range r.Packages {
		switch {
		case have == "":
			later = append(later, p)
		case agentproto.SameVersion(p.Version, have):
			same = append(same, p)
		case r.ServerURL != "" && agentproto.NewerVersion(p.Version, have):
			later = append(later, p)
		}
	}
	if pkg, ok := choose(same, formats); ok {
		return pkg, false, nil
	}
	if pkg, ok := choose(later, formats); ok {
		return pkg, have != "", nil
	}
	if have == "" {
		return pkg, false, fmt.Errorf("the patching engine offered no package this device installs (it installs %s)", strings.Join(formats, " or "))
	}
	if r.ServerURL == "" {
		return pkg, false, fmt.Errorf("the patching engine offered no package of version %s, the one installed (it installs %s)", have, strings.Join(formats, " or "))
	}
	return pkg, false, fmt.Errorf("the patching engine offered no package of version %s, the one installed, or of a later one (it installs %s)",
		have, strings.Join(formats, " or "))
}

// Repair puts the EasyPatch agent's program and service back with a package
// the signed instruction offers: the version installed is reinstalled over
// the agent, and where the program is gone or that version is not offered,
// the one offered is installed. within bounds the download and the package
// manager.
func (i *Installer) Repair(ctx, within context.Context, r *agentproto.RepairEasyPatch) error {
	if r == nil {
		return errors.New("the instruction carries no package")
	}
	sys, re, err := i.reinstaller()
	if err != nil {
		return err
	}
	formats, err := sys.Formats()
	if err != nil {
		return err
	}
	if err := i.claimRepair(); err != nil {
		return err
	}
	defer i.releaseRepair()
	// An agent that is not enrolled is not this repair's to touch.
	var have string
	if i.Present != nil {
		if st := i.Present(ctx); st != nil {
			if st.Status == notEnrolled {
				return errors.New("the EasyPatch agent here is not enrolled; a repair keeps an enrollment and makes none")
			}
			have = st.Version
		}
	}
	pkg, update, err := pick(r, have, formats)
	if err != nil {
		return err
	}
	dir := filepath.Join(i.Dir, "easypatch")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("creating the download directory: %w", err)
	}
	file := filepath.Join(dir, pkg.FileName)
	defer os.Remove(file)
	if err := i.fetch(within, &agentproto.EasyPatchInstallPayload{CACert: r.CACert}, pkg, file); err != nil {
		return err
	}
	if within.Err() != nil {
		return errors.New("the EasyRMM agent stopped before the EasyPatch agent was repaired")
	}
	// As an install, the package manager is not interrupted when the agent
	// stops, only when it runs too long.
	until, _ := within.Deadline()
	work, cancel := context.WithDeadline(context.WithoutCancel(within), until)
	defer cancel()
	installed, err := i.putBack(work, sys, re, r, pkg, file, update, have == "")
	if err != nil {
		return err
	}
	if i.Finished != nil {
		defer i.Finished()
	}
	// The package starts the service; a restart makes sure of it.
	if i.Services != nil {
		if err := i.Services.Restart(work, re.Service()); err != nil {
			return fmt.Errorf("the package is back in place, but restarting the EasyPatch agent's service failed: %w", err)
		}
	}
	if installed && i.Present != nil {
		// An installer ran where a program was gone or older. It made no
		// enrollment, so the one the agent kept must still be there.
		switch st := i.Present(work); {
		case st == nil:
			return errors.New("the EasyPatch agent's installer ran, but its program is not on this device")
		case st.Status == notEnrolled:
			return errors.New("the EasyPatch agent's program is back, but its enrollment on this device is gone, and a repair makes none; install the EasyPatch agent on this device again")
		}
	}
	return nil
}

// putBack runs the package manager. A package of the version installed is
// reinstalled. One of a later version is installed, which updates the agent.
// Where the program is gone, the package manager may still list the package
// (its files were deleted) or not (it was removed, or an update of it was
// cut short): the first is a reinstall and the second an install, so the
// reinstall is tried and the install follows where it fails. The install
// follows too where the reinstall says the package is not listed
// (ErrNotListed), whatever the program left on disk reports. installed says
// an installer ran.
func (i *Installer) putBack(ctx context.Context, sys System, re Reinstaller, r *agentproto.RepairEasyPatch,
	pkg agentproto.EasyPatchPackage, file string, update, gone bool) (installed bool, err error) {
	as := &agentproto.EasyPatchInstallPayload{ServerURL: r.ServerURL, CACert: r.CACert}
	if update {
		return true, sys.Install(ctx, as, pkg, file)
	}
	err = re.Reinstall(ctx, pkg, file)
	if err == nil || r.ServerURL == "" || (!gone && !errors.Is(err, ErrNotListed)) {
		return false, err
	}
	if e := sys.Install(ctx, as, pkg, file); e != nil {
		return true, fmt.Errorf("%w (reinstalling it was tried first: %w)", e, err)
	}
	return true, nil
}
