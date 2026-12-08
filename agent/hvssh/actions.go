package hvssh

import (
	"context"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/agent/hvrelay"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// session is an action's open connection with what it needs to say about it.
type session struct {
	g     *guest
	proof hvrelay.Proof
}

// open connects with the pinned key and the account, the way every action but the probe does.
func (m *Manager) open(ctx context.Context, t target, pin string, c creds) (*session, *hvrelay.Refusal) {
	if !hostKeyPattern.MatchString(pin) || !c.valid() {
		return nil, refuse("bad_params")
	}
	methods, ref := authMethods(c)
	if ref != nil {
		return nil, ref
	}
	cl, _, proof, ref := m.connect(ctx, t, pin, c.User, methods)
	if ref != nil {
		return nil, ref
	}
	sudo := c.Sudo
	if len(sudo) == 0 {
		// The account's own password is the usual sudo password.
		sudo = c.Password
	}
	return &session{g: &guest{cl: cl, sudoPw: append([]byte(nil), sudo...)}, proof: proof}, nil
}

func (s *session) close() {
	clear(s.g.sudoPw)
	_ = s.g.cl.Close()
}

// stopped is the result for a connection that broke or timed out mid-action: the guest is not known to be in any state.
func (m *Manager) stopped(name string, sc *scrubber, err error) string {
	m.cfg.Log.Warn("hyper-v ssh action stopped", "action", name, "err", sc.text(err.Error()))
	return fail(refuse("ssh_unreachable"))
}

// ProbeHandler is the native handler of hyperv.vm_agent_ssh_probe: it proves the address, opens SSH, reads the server's banner and
// host key, and stops before any credential is sent.
func (m *Manager) ProbeHandler(ctx context.Context, params []byte) string {
	var p hvaccess.VMAgentSSHProbeParams
	if !decode(params, &p) {
		return fail(refuse("bad_params"))
	}
	t, ref := checkTarget(p.VMID, p.SSHAddress, p.SSHPort)
	if ref != nil {
		return fail(ref)
	}
	if !m.acquire(ctx) {
		return fail(refuse("agent_lost"))
	}
	defer m.release()
	ctx, cancel := context.WithTimeout(ctx, probeWait)
	defer cancel()
	_, h, proof, ref := m.connect(ctx, t, "", "easyrmm-probe", nil)
	if ref != nil {
		return fail(ref)
	}
	m.cfg.Log.Info("hyper-v ssh probe", "vm", proof.VMName)
	return ok(hvaccess.VMAgentSSHProbeResult{Address: proof.Addr.String(), Port: t.Port, Banner: h.banner, HostKey: h.finger})
}

// PreflightHandler is the native handler of hyperv.vm_agent_ssh_preflight: with the account typed, can the VM be logged in to, does
// the account get root, is there no agent, does the guest have what the installer needs, and can it reach the server. It writes
// nothing and mints nothing.
func (m *Manager) PreflightHandler(ctx context.Context, params []byte) string {
	var p hvaccess.VMAgentSSHPreflightParams
	ok1 := decode(params, &p)
	c := creds{User: p.GuestUser, Password: p.GuestPassword, Key: p.SSHPrivateKey, Passphrase: p.SSHKeyPassphrase, Sudo: p.SudoPassword}
	defer c.zero()
	also, alsoOK := splitOrigins(p.AlsoUrls)
	if !ok1 || !alsoOK || !urlPattern.MatchString(p.ServerURL) || !validCurlPin(p.CurlPin) {
		return fail(refuse("bad_params"))
	}
	t, ref := checkTarget(p.VMID, p.SSHAddress, p.SSHPort)
	if ref != nil {
		return fail(ref)
	}
	if !m.acquire(ctx) {
		return fail(refuse("agent_lost"))
	}
	defer m.release()
	ctx, cancel := context.WithTimeout(ctx, checkWait)
	defer cancel()
	sc := newScrubber(c.User, c.Password, c.Key, c.Passphrase, c.Sudo)
	s, ref := m.open(ctx, t, p.SSHHostKey, c)
	if ref != nil {
		return fail(ref)
	}
	defer s.close()
	r, err := s.g.checks(ctx, checkIn{ServerURL: p.ServerURL, CurlPin: p.CurlPin, Reach: true, Also: also})
	if err != nil {
		return m.stopped("preflight", sc, err)
	}
	res := hvaccess.VMAgentSSHPreflightResult{Ok: r == nil, VMID: t.VMID, OS: hvaccess.GuestOSLinux}
	if r != nil {
		res.Step, res.Code, res.Address = r.step, r.code, r.address
	} else if s.g.partial {
		res.Step, res.Code = "agent", "partially_installed"
	}
	m.cfg.Log.Info("hyper-v ssh preflight", "vm", s.proof.VMName, "code", res.Code)
	return ok(res)
}

// InstallHandler is the native handler of hyperv.vm_agent_install_ssh_start: it logs in, checks again, and starts the installer as a
// transient unit that outlives the SSH session. It returns when the unit has started; the enrollment is the server's to watch.
func (m *Manager) InstallHandler(ctx context.Context, params []byte) string {
	var p hvaccess.VMAgentInstallSSHStartParams
	ok1 := decode(params, &p)
	c := creds{User: p.GuestUser, Password: p.GuestPassword, Key: p.SSHPrivateKey, Passphrase: p.SSHKeyPassphrase, Sudo: p.SudoPassword}
	defer c.zero()
	defer p.Token.Zero()
	if !ok1 || !installPattern.MatchString(p.InstallID) || !urlPattern.MatchString(p.ServerURL) || !validCurlPin(p.CurlPin) || len(p.Token) < 16 || len(p.Token) > 256 {
		return fail(refuse("bad_params"))
	}
	t, ref := checkTarget(p.VMID, p.SSHAddress, p.SSHPort)
	if ref != nil {
		return fail(ref)
	}
	if !m.acquire(ctx) {
		return fail(refuse("agent_lost"))
	}
	defer m.release()
	ctx, cancel := context.WithTimeout(ctx, installWait)
	defer cancel()
	sc := newScrubber(c.User, c.Password, c.Key, c.Passphrase, c.Sudo, p.Token)
	s, ref := m.open(ctx, t, p.SSHHostKey, c)
	if ref != nil {
		return fail(ref)
	}
	defer s.close()
	if r, err := s.g.checks(ctx, checkIn{ServerURL: p.ServerURL, CurlPin: p.CurlPin}); err != nil {
		return m.stopped("install", sc, err)
	} else if r != nil {
		return fail(refuse(r.code))
	}
	if err := s.g.start(ctx, idEight(p.InstallID), p.ServerURL, p.CurlPin, p.Token); err != nil {
		m.cfg.Log.Warn("hyper-v ssh install did not start", "vm", s.proof.VMName, "err", sc.text(err.Error()))
		return fail(refuse("install_failed"))
	}
	m.cfg.Log.Info("hyper-v ssh install started", "vm", s.proof.VMName, "install", idEight(p.InstallID))
	return ok(hvaccess.VMAgentInstallSSHStartResult{OpID: p.InstallID, InstallID: p.InstallID})
}

// CleanupHandler is the native handler of hyperv.vm_agent_ssh_cleanup: it removes only what this install made, by its ID.
func (m *Manager) CleanupHandler(ctx context.Context, params []byte) string {
	var p hvaccess.VMAgentSSHCleanupParams
	ok1 := decode(params, &p)
	c := creds{User: p.GuestUser, Password: p.GuestPassword, Key: p.SSHPrivateKey, Passphrase: p.SSHKeyPassphrase, Sudo: p.SudoPassword}
	defer c.zero()
	if !ok1 || !installPattern.MatchString(p.InstallID) {
		return fail(refuse("bad_params"))
	}
	t, ref := checkTarget(p.VMID, p.SSHAddress, p.SSHPort)
	if ref != nil {
		return fail(ref)
	}
	if !m.acquire(ctx) {
		return fail(refuse("agent_lost"))
	}
	defer m.release()
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	sc := newScrubber(c.User, c.Password, c.Key, c.Passphrase, c.Sudo)
	s, ref := m.open(ctx, t, p.SSHHostKey, c)
	if ref != nil {
		return fail(ref)
	}
	defer s.close()
	code, err := s.g.escalate(ctx)
	if err != nil {
		return m.stopped("cleanup", sc, err)
	}
	if code != "" {
		return fail(refuse(code))
	}
	n, err := s.g.cleanup(ctx, idEight(p.InstallID))
	if err != nil {
		m.cfg.Log.Warn("hyper-v ssh clean-up failed", "vm", s.proof.VMName, "err", sc.text(err.Error()))
		return fail(refuse("install_failed"))
	}
	m.cfg.Log.Info("hyper-v ssh clean-up", "vm", s.proof.VMName, "removed", n)
	return ok(hvaccess.VMAgentSSHCleanupResult{Ok: true, Removed: n})
}

// splitOrigins reads the space-separated other origins of a check: at most four, each one the server's address form (https, host and port).
func splitOrigins(list string) ([]string, bool) {
	if list == "" {
		return nil, true
	}
	out := strings.Fields(list)
	if len(out) > 4 {
		return nil, false
	}
	for _, u := range out {
		if !urlPattern.MatchString(u) {
			return nil, false
		}
	}
	return out, true
}
