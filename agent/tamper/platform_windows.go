//go:build windows

package tamper

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"

	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/meshagent"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

const uninstallKeys = `SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall`

// Services are the two the protection covers.
var Services = []string{host.AgentWindowsService, meshagent.WindowsService}

// winPlatform is the Windows enforcement.
type winPlatform struct {
	mu   sync.Mutex
	seen map[string]bool // services seen present, so that a later absence is a deletion
}

// NewPlatform is the Windows enforcement.
func NewPlatform() Platform { return &winPlatform{seen: map[string]bool{}} }

func openService(scm windows.Handle, name string, access uint32) (windows.Handle, error) {
	p, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return 0, err
	}
	return windows.OpenService(scm, p, access)
}

func openSCM() (windows.Handle, error) {
	return windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
}

// Apply puts the protection in place and returns what had been undone.
func (w *winPlatform) Apply(_ context.Context) ([]Finding, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	scm, err := openSCM()
	if err != nil {
		return nil, fmt.Errorf("opening the service manager: %w", err)
	}
	defer func() { _ = windows.CloseServiceHandle(scm) }()
	var out []Finding
	var errs []error
	for _, name := range Services {
		f, err := w.applyService(scm, name)
		out = append(out, f...)
		if err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", name, err))
		}
	}
	if f, err := setARP(true); err != nil {
		errs = append(errs, fmt.Errorf("the Programs and Features entry: %w", err))
	} else if f != "" {
		out = append(out, Finding{Kind: agentproto.TamperProtectionReverted, Detail: f})
	}
	return out, errors.Join(errs...)
}

func (w *winPlatform) applyService(scm windows.Handle, name string) ([]Finding, error) {
	h, err := openService(scm, name, windows.SERVICE_ALL_ACCESS)
	if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		// The agent's own service cannot be unseen while the agent runs
		// from it; MeshAgent is a deletion only if it was there before.
		if w.seen[name] || name == host.AgentWindowsService {
			delete(w.seen, name)
			return []Finding{{Kind: agentproto.TamperServiceDeleted, Detail: name + " service was deleted"}}, nil
		}
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer func() { _ = windows.CloseServiceHandle(h) }()
	w.seen[name] = true
	s := &mgr.Service{Name: name, Handle: h}
	var out []Finding
	var errs []error
	cfg, err := s.Config()
	if err != nil {
		errs = append(errs, err)
	} else if cfg.StartType != mgr.StartAutomatic {
		kind, what := agentproto.TamperProtectionReverted, fmt.Sprintf("%s start type set to %s", name, startTypeName(cfg.StartType))
		if cfg.StartType == mgr.StartDisabled {
			kind = agentproto.TamperServiceDisabled
		}
		cfg.StartType = mgr.StartAutomatic
		if err := s.UpdateConfig(cfg); err != nil {
			errs = append(errs, fmt.Errorf("setting the start type back: %w", err))
		}
		out = append(out, Finding{Kind: kind, Detail: what})
	}
	if st, err := s.Query(); err != nil {
		errs = append(errs, err)
	} else if st.State == svc.Stopped {
		out = append(out, Finding{Kind: agentproto.TamperServiceStopped, Detail: name + " service was stopped"})
		if err := s.Start(); err != nil {
			errs = append(errs, fmt.Errorf("starting it: %w", err))
		}
	}
	open, err := daclOpen(h)
	if err != nil {
		errs = append(errs, err)
	} else if open {
		out = append(out, Finding{Kind: agentproto.TamperProtectionReverted, Detail: name + " service access list was opened"})
		if err := setServiceDACL(h, LockedSDDL, true); err != nil {
			errs = append(errs, fmt.Errorf("locking it: %w", err))
		}
	}
	return out, errors.Join(errs...)
}

func startTypeName(t uint32) string {
	switch t {
	case mgr.StartDisabled:
		return "Disabled"
	case mgr.StartManual:
		return "Manual"
	}
	return fmt.Sprintf("%d", t)
}

// Release gives the services the default access list back and shows the
// agent in Programs & Features.
func (w *winPlatform) Release(_ context.Context) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	scm, err := openSCM()
	if err != nil {
		return fmt.Errorf("opening the service manager: %w", err)
	}
	defer func() { _ = windows.CloseServiceHandle(scm) }()
	var errs []error
	for _, name := range Services {
		h, err := openService(scm, name, windows.WRITE_DAC|windows.READ_CONTROL)
		if errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
			continue
		}
		if err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", name, err))
			continue
		}
		if err := setServiceDACL(h, DefaultSDDL, false); err != nil {
			errs = append(errs, fmt.Errorf("%s: %w", name, err))
		}
		_ = windows.CloseServiceHandle(h)
	}
	if _, err := setARP(false); err != nil {
		errs = append(errs, fmt.Errorf("the Programs and Features entry: %w", err))
	}
	return errors.Join(errs...)
}

// IsAccessDenied reports whether err is Windows refusing the caller.
func IsAccessDenied(err error) bool { return errors.Is(err, windows.ERROR_ACCESS_DENIED) }

// setServiceDACL sets a service's access list from SDDL, protected or not.
func setServiceDACL(h windows.Handle, sddl string, protected bool) error {
	sd, err := windows.SecurityDescriptorFromString(sddl)
	if err != nil {
		return err
	}
	acl, _, err := sd.DACL()
	if err != nil {
		return err
	}
	info := windows.SECURITY_INFORMATION(windows.DACL_SECURITY_INFORMATION | windows.UNPROTECTED_DACL_SECURITY_INFORMATION)
	if protected {
		info = windows.DACL_SECURITY_INFORMATION | windows.PROTECTED_DACL_SECURITY_INFORMATION
	}
	return windows.SetSecurityInfo(h, windows.SE_SERVICE, info, nil, nil, acl, nil)
}

// daclOpen reports whether a service's access list lets anyone but SYSTEM do
// more than read, or is not protected from inheritance.
func daclOpen(h windows.Handle) (bool, error) {
	sd, err := windows.GetSecurityInfo(h, windows.SE_SERVICE, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return false, err
	}
	control, _, err := sd.Control()
	if err != nil {
		return false, err
	}
	acl, _, err := sd.DACL()
	if err != nil {
		return false, err
	}
	if acl == nil || control&windows.SE_DACL_PROTECTED == 0 {
		return true, nil // no list at all grants everyone everything
	}
	for i := uint32(0); i < uint32(acl.AceCount); i++ {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(acl, i, &ace); err != nil {
			return false, err
		}
		if ace.Header.AceType != windows.ACCESS_ALLOWED_ACE_TYPE {
			continue
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		if ExcessRights(sid.String(), uint32(ace.Mask)) {
			return true, nil
		}
	}
	return false, nil
}

// uninstallKey finds the agent's MSI entry under the Uninstall key.
func uninstallKey(access uint32) (registry.Key, error) {
	root, err := registry.OpenKey(registry.LOCAL_MACHINE, uninstallKeys, registry.ENUMERATE_SUB_KEYS|registry.WOW64_64KEY)
	if err != nil {
		return 0, err
	}
	defer func() { _ = root.Close() }()
	names, err := root.ReadSubKeyNames(-1)
	if err != nil {
		return 0, err
	}
	for _, n := range names {
		k, err := registry.OpenKey(registry.LOCAL_MACHINE, uninstallKeys+`\`+n, access|registry.QUERY_VALUE|registry.WOW64_64KEY)
		if err != nil {
			continue
		}
		dn, _, _ := k.GetStringValue("DisplayName")
		pub, _, _ := k.GetStringValue("Publisher")
		wi, _, _ := k.GetIntegerValue("WindowsInstaller")
		if IsAgentUninstallKey(dn, pub, uint32(wi&0xffffffff)) { //nolint:gosec // masked
			return k, nil
		}
		_ = k.Close()
	}
	return 0, registry.ErrNotExist
}

// setARP sets (hide) or clears SystemComponent on the agent's uninstall key.
// An agent not installed by the MSI has no such key, and nothing to do. It
// returns what it found changed by hand: the flag missing while hiding.
func setARP(hide bool) (found string, err error) {
	k, err := uninstallKey(registry.SET_VALUE)
	if errors.Is(err, registry.ErrNotExist) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	defer func() { _ = k.Close() }()
	v, _, verr := k.GetIntegerValue("SystemComponent")
	if hide {
		if verr == nil && v == 1 {
			return "", nil
		}
		return "the Programs & Features entry was shown again", k.SetDWordValue("SystemComponent", 1)
	}
	if verr != nil {
		return "", nil
	}
	return "", k.DeleteValue("SystemComponent")
}

// Actor reads the Security log for who acted on a service or the uninstall
// since a time (events 4674, 4798), best effort: "" when the log is not
// audited or says nothing.
func (w *winPlatform) Actor(ctx context.Context, since time.Time) string {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return ""
	}
	ms := time.Since(since).Milliseconds()
	if ms < 1000 {
		ms = 1000
	}
	q := fmt.Sprintf("*[System[(EventID=4674 or EventID=4798) and TimeCreated[timediff(@SystemTime) <= %d]]]", ms)
	cmd := exec.CommandContext(ctx, sys+`\wevtutil.exe`, "qe", "Security", "/q:"+q, "/c:1", "/rd:true", "/f:xml") //nolint:gosec // the system's own program
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	b, err := cmd.Output()
	if err != nil {
		return ""
	}
	return ParseActor(strings.ReplaceAll(string(b), `"`, `'`))
}
