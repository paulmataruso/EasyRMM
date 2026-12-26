package agentinstall

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/install"
)

// hostRow is the Hyper-V host an install goes through.
type hostRow struct {
	id, org, site uuid.UUID
	name          string
}

// host finds a Hyper-V host the caller may use for installs: a Windows computer in the caller's scope and the development scope, where the
// caller sees Hyper-V (hyperv.view) and may manage it (hyperv.manage). Anything else, another organization's host included, is not found; a
// caller who sees but may not manage is refused.
func (s *Service) host(ctx context.Context, c access.Caller, id uuid.UUID) (*hostRow, error) {
	if c.Principal == nil || c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	var h hostRow
	var platform string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, site_id, name, platform FROM devices WHERE id = $1`, id).Scan(&h.id, &h.org, &h.site, &h.name, &platform)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	site := rbac.Site(h.org, h.site)
	if platform != "windows" || !devscope.Allowed(h.org) || !c.Can(rbac.PermHyperVView, site) {
		return nil, apperr.NotFound()
	}
	if err := c.Require(rbac.PermHyperVManage, site); err != nil {
		return nil, err
	}
	return &h, nil
}

// vmInfo is what the host's latest inventory says of a VM.
type vmInfo struct {
	id, name, state string
}

// inventoryVM looks a VM up in the latest inventory the server holds for the host. A VM the inventory does not list, or a host with no
// inventory, is not found: only a VM the host has can be installed in.
func (s *Service) inventoryVM(ctx context.Context, host uuid.UUID, vmID string) (*vmInfo, error) {
	id, ok := normGUID(vmID)
	if !ok {
		return nil, apperr.NotFound()
	}
	var raw []byte
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT data FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory' AND params_hash = ''`, host).Scan(&raw)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	var inv struct {
		VMs []struct {
			ID    string `json:"id"`
			Name  string `json:"name"`
			State string `json:"state"`
		} `json:"vms"`
	}
	if err := json.Unmarshal(raw, &inv); err != nil {
		return nil, apperr.NotFound()
	}
	for _, v := range inv.VMs {
		if got, ok := normGUID(v.ID); ok && got == id {
			return &vmInfo{id: id, name: cleanText(v.Name, 256), state: v.State}, nil
		}
	}
	return nil, apperr.NotFound()
}

// stateRefusal says whether the inventory's state (snake case) lets an install start: the VM must be running.
func stateRefusal(state string) string {
	switch state {
	case "running", "running_critical":
		return ""
	case "paused":
		return "vm_not_running"
	}
	return "vm_not_running"
}

// linkedOnline says the VM is linked to a computer whose agent was heard lately: it already has an EasyRMM agent.
func (s *Service) linkedOnline(ctx context.Context, host uuid.UUID, vmID string) (*DeviceRef, bool, error) {
	var ref DeviceRef
	var seen *time.Time
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT d.id, d.name, d.agent_last_seen_at FROM hyperv_guests g JOIN devices d ON d.id = g.guest_device_id
			WHERE g.host_device_id = $1 AND g.vm_id = $2 AND g.link_state = 'linked'`, host, vmID).Scan(&ref.ID, &ref.Name, &seen)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	return &ref, seen != nil && s.now().Sub(*seen) <= OnlineWithin, nil
}

// AddressOption is an address of the server the VM may be told to install from.
type AddressOption struct {
	URL     string `json:"url"`
	Default bool   `json:"default"`
}

// Options is what the install dialog starts from.
type Options struct {
	VMID    string `json:"vmId"`
	VMName  string `json:"vmName"`
	VMState string `json:"vmState"`
	// Blocked is the refusal code that stops an install now, or "": the VM is not running, an install is open, it has an agent already.
	Blocked   string          `json:"blocked,omitempty"`
	Addresses []AddressOption `json:"addresses"`
	// Linked is the computer the VM is linked to, and Online says its agent is heard from.
	Linked *DeviceRef `json:"linked"`
	Online bool       `json:"online"`
	// Open is the install in progress, if any, and Last the latest one that ended.
	Open *Install `json:"open"`
	Last *Install `json:"last"`
	// Windows and Linux are the guests an install goes into: PowerShell Direct, and SSH from the host's agent.
	Windows bool `json:"windows"`
	Linux   bool `json:"linux"`
}

// Options reads what the dialog needs for one VM: the server addresses to try, what is in the way, and the install in progress.
func (s *Service) Options(ctx context.Context, c access.Caller, hostID uuid.UUID, vmID string) (*Options, error) {
	h, err := s.host(ctx, c, hostID)
	if err != nil {
		return nil, err
	}
	v, err := s.inventoryVM(ctx, h.id, vmID)
	if err != nil {
		return nil, err
	}
	out := &Options{VMID: v.id, VMName: v.name, VMState: v.state, Addresses: []AddressOption{}, Windows: true, Linux: true}
	for i, a := range s.listAddresses() {
		out.Addresses = append(out.Addresses, AddressOption{URL: a.URL, Default: i == 0})
	}
	ref, online, err := s.linkedOnline(ctx, h.id, v.id)
	if err != nil {
		return nil, err
	}
	out.Linked, out.Online = ref, online
	open, last, err := s.current(ctx, c, h.org, v.id)
	if err != nil {
		return nil, err
	}
	out.Open, out.Last = open, last
	switch {
	case out.Open != nil:
		out.Blocked = "already_running"
	case out.Linked != nil && out.Online:
		out.Blocked = "already_installed"
	default:
		out.Blocked = stateRefusal(v.state)
	}
	return out, nil
}

// current reads the open install of a VM in an organization and the latest one that ended, as the caller sees them.
func (s *Service) current(ctx context.Context, c access.Caller, org uuid.UUID, vmID string) (open, last *Install, err error) {
	me := uuid.Nil
	if c.Principal != nil {
		me = c.Principal.UserID
	}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		x, err := scanInstall(tx.QueryRow(ctx, `SELECT `+installColumns+installFrom+` WHERE i.organization_id = $1 AND i.vm_id = $2 AND i.state IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval')`, org, vmID), me)
		switch {
		case err == nil:
			open = x
		case !errors.Is(err, pgx.ErrNoRows):
			return err
		}
		x, err = scanInstall(tx.QueryRow(ctx, `SELECT `+installColumns+installFrom+` WHERE i.organization_id = $1 AND i.vm_id = $2 AND i.state NOT IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval')
			ORDER BY i.created_at DESC LIMIT 1`, org, vmID), me)
		switch {
		case err == nil:
			last = x
		case !errors.Is(err, pgx.ErrNoRows):
			return err
		}
		return nil
	})
	return open, last, err
}

// Get reads one install as the caller sees it: the caller needs hyperv.view at the host's site, otherwise it is not found.
func (s *Service) Get(ctx context.Context, c access.Caller, id uuid.UUID) (*Install, error) {
	me := uuid.Nil
	if c.Principal != nil {
		me = c.Principal.UserID
	}
	var x *Install
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		x, err = scanInstall(tx.QueryRow(ctx, `SELECT `+installColumns+installFrom+` WHERE i.id = $1`, id), me)
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermHyperVView, rbac.Site(x.OrganizationID, x.SiteID)) || !devscope.Allowed(x.OrganizationID) {
		return nil, apperr.NotFound()
	}
	return x, nil
}

// Account is the guest account an install or a check uses. The password is zeroed by the service once used.
type Account struct {
	User     string
	Password hvaccess.Secret
	// UseAD asks for the organization's or the site's Active Directory account (ADR-0125) instead of a typed one, for a
	// domain-joined Windows guest.
	UseAD bool
}

const (
	maxUserLen = 255
	maxPassLen = 1024
)

// Resolver finds the saved guest account that applies to a VM of a host (the saved-account store's level chain: device, group, site,
// organization). The password is opened for this one use, and the service zeroes it.
type Resolver interface {
	ResolveGuestAccount(ctx context.Context, c access.Caller, r ResolveRequest) (Account, bool, error)
}

// ResolveRequest says which VM of which host an account is wanted for, and the web session that asks (the saved account's use is checked
// against it: the person's step-up, the right to remote desktop).
type ResolveRequest struct {
	Host, Org, Site, WebSession uuid.UUID
	VMID                        string
	SourceIP                    string
}

// SetResolver gives the service the saved-account resolver. Until it is set no account resolves, and an install asks for one.
func (s *Service) SetResolver(r Resolver) {
	s.mu.Lock()
	s.resolver = r
	s.mu.Unlock()
}

// typed says the request carries an account of its own (a user, a password, or a key).
func typed(a Account, x *SSH) bool {
	return a.User != "" || len(a.Password) > 0 || (x != nil && len(x.PrivateKey) > 0)
}

// useAccount fills the account from the saved one when the request carries none. With none saved the install needs one typed, once:
// account_needed, before any job exists. A request may instead ask for the Active Directory account.
func (s *Service) useAccount(ctx context.Context, c access.Caller, h *hostRow, os, vmID string, web uuid.UUID, a *Account, x *SSH) error {
	if a.UseAD {
		return s.useADAccount(ctx, c, h.id, h.org, h.site, os, vmID, a, x)
	}
	if typed(*a, x) {
		return nil
	}
	s.mu.Lock()
	r := s.resolver
	s.mu.Unlock()
	if r == nil {
		return refusal("account_needed")
	}
	got, ok, err := r.ResolveGuestAccount(ctx, c, ResolveRequest{Host: h.id, Org: h.org, Site: h.site, WebSession: web, VMID: vmID, SourceIP: addrText(c)})
	if err != nil {
		return err
	}
	if !ok {
		got.Password.Zero()
		return refusal("account_needed")
	}
	*a = got
	return nil
}

func validAccount(a Account) error {
	f := apperr.Fields{}
	f.Check(a.User != "" && len(a.User) <= maxUserLen && cleanText(a.User, maxUserLen+1) == a.User, "guestUser", "Enter the account name.")
	f.Check(len(a.Password) > 0 && len(a.Password) <= maxPassLen && !slices.Contains(a.Password, 0), "guestPassword", "Enter the password (at most 1024 characters).")
	return f.Err()
}

// SSH is how the host's agent gets into a Linux guest: where, the host key the operator confirmed, and the account's other secrets. The
// account's user and password are the Account's. A key is the base64 of its PEM, since a request parameter holds no line break. Every
// secret is zeroed by the service once used.
type SSH struct {
	Address string
	Port    int
	// HostKey is the SHA-256 fingerprint the operator confirmed (the probe showed it).
	HostKey       string
	PrivateKey    hvaccess.Secret
	KeyPassphrase hvaccess.Secret
	SudoPassword  hvaccess.Secret
}

func (x *SSH) zero() {
	if x != nil {
		x.PrivateKey.Zero()
		x.KeyPassphrase.Zero()
		x.SudoPassword.Zero()
	}
}

var (
	hostKeyForm = regexp.MustCompile(`^SHA256:[A-Za-z0-9+/]{43}$`)
	keyForm     = regexp.MustCompile(`^[A-Za-z0-9+/=]*$`)
)

// maxKeyLen is the longest key, as base64 of its PEM, a request may carry.
const maxKeyLen = install.SSHPrivateKeyMax

// validLinux checks a Linux guest's account and way in: a user, a password or a key, a literal address, a port that is not the
// console's, and the host key the operator confirmed. The agent proves the address again; this only refuses what is plainly wrong.
func validLinux(a Account, x *SSH) error {
	f := apperr.Fields{}
	f.Check(a.User != "" && len(a.User) <= maxUserLen && cleanText(a.User, maxUserLen+1) == a.User, "guestUser", "Enter the account name.")
	if x == nil {
		f.Check(false, "sshAddress", "Enter the machine's address.")
		return f.Err()
	}
	f.Check(len(a.Password) <= maxPassLen && !slices.Contains(a.Password, 0), "guestPassword", "The password is at most 1024 characters.")
	f.Check(len(x.PrivateKey) <= maxKeyLen && keyForm.Match(x.PrivateKey), "sshPrivateKey", "The private key could not be read.")
	f.Check(len(a.Password) > 0 || len(x.PrivateKey) > 0, "guestPassword", "Enter the password or paste a private key.")
	f.Check(len(x.KeyPassphrase) <= maxPassLen && len(x.SudoPassword) <= maxPassLen, "sudoPassword", "A password is at most 1024 characters.")
	_, err := netip.ParseAddr(x.Address)
	f.Check(err == nil && len(x.Address) <= 64, "sshAddress", "Enter the machine's address as numbers, without a port.")
	f.Check(x.Port == 0 || (x.Port >= 1 && x.Port <= 65535 && x.Port != 2179), "sshPort", "Enter a port from 1 to 65535.")
	f.Check(hostKeyForm.MatchString(x.HostKey), "sshHostKey", "Confirm the machine's SSH key first.")
	return f.Err()
}

// sshParams are the parameters every Linux action shares, with the secrets as the action takes them.
func sshParams(a Account, x *SSH) map[string]any {
	p := map[string]any{"sshAddress": x.Address, "sshHostKey": x.HostKey, "guestUser": a.User}
	if x.Port != 0 {
		p["sshPort"] = x.Port
	}
	if len(a.Password) > 0 {
		p["guestPassword"] = string(a.Password)
	}
	if len(x.PrivateKey) > 0 {
		p["sshPrivateKey"] = string(x.PrivateKey)
	}
	if len(x.KeyPassphrase) > 0 {
		p["sshKeyPassphrase"] = string(x.KeyPassphrase)
	}
	if len(x.SudoPassword) > 0 {
		p["sudoPassword"] = string(x.SudoPassword)
	}
	return p
}

// checkParams are the action and the parameters of a check: what the agent's strict decoder (or the Windows action's parameter list) takes.
func checkParams(os, vmID string, addr Address, also string, a Account, x *SSH) (string, map[string]any) {
	if os == hvaccess.GuestOSLinux {
		params := sshParams(a, x)
		params["vmId"], params["serverUrl"] = vmID, addr.URL
		if addr.CurlPin != "" {
			params["curlPin"] = addr.CurlPin
		}
		if also != "" {
			params["alsoUrls"] = also
		}
		return actionSSHPreflight, params
	}
	params := map[string]any{"vmId": vmID, "os": hvaccess.GuestOSWindows, "serverUrl": addr.URL, "guestUser": a.User, "guestPassword": string(a.Password)}
	if addr.KeyPin != "" {
		params["keyPin"] = addr.KeyPin
	}
	if also != "" {
		params["alsoUrls"] = also
	}
	return actionPreflight, params
}

// startParams are the action and the parameters of an install's start. vmName is the destructive action's confirmed subject: the
// Linux contract carries it too, so the agent's strict decoder takes it.
func startParams(os string, v *vmInfo, id uuid.UUID, addr Address, a Account, x *SSH, token string) (string, map[string]any) {
	if os == hvaccess.GuestOSLinux {
		params := sshParams(a, x)
		params["vmId"], params["vmName"], params["installId"], params["serverUrl"], params["token"] = v.id, v.name, id.String(), addr.URL, token
		if addr.CurlPin != "" {
			params["curlPin"] = addr.CurlPin
		}
		return actionSSHStart, params
	}
	params := map[string]any{"vmId": v.id, "vmName": v.name, "installId": id.String(), "serverUrl": addr.URL, "guestUser": a.User,
		"guestPassword": string(a.Password), "token": token, "opId": id.String()}
	if addr.KeyPin != "" {
		params["keyPin"] = addr.KeyPin
	}
	return actionStart, params
}

// cleanupParams are the action and the parameters of a clean-up of one install.
func cleanupParams(x *Install, a Account, ssh *SSH) (string, map[string]any) {
	if x.OS == hvaccess.GuestOSLinux {
		params := sshParams(a, ssh)
		params["vmId"], params["vmName"], params["installId"] = x.VMID, x.VMName, x.ID.String()
		return actionSSHCleanup, params
	}
	return actionCleanup, map[string]any{"vmId": x.VMID, "vmName": x.VMName, "installId": x.ID.String(), "os": x.OS, "guestUser": a.User, "guestPassword": string(a.Password)}
}

// address finds the server address a request names among the ones the server offers: the guest is never sent to an address of anyone's
// own choosing.
func (s *Service) address(url string) (Address, error) {
	for _, a := range s.listAddresses() {
		if a.URL == url {
			return a, nil
		}
	}
	return Address{}, apperr.Invalid("serverUrl", "Choose one of the addresses of this server in the list.")
}

// Probe starts the read of what the host can tell about a VM with no credential. It answers the run to follow.
func (s *Service) Probe(ctx context.Context, c access.Caller, hostID uuid.UUID, vmID string) (uuid.UUID, error) {
	h, err := s.host(ctx, c, hostID)
	if err != nil {
		return uuid.Nil, err
	}
	v, err := s.inventoryVM(ctx, h.id, vmID)
	if err != nil {
		return uuid.Nil, err
	}
	params, _ := json.Marshal(map[string]string{"vmId": v.id})
	return s.jobs.Run(ctx, c, h.id, actionProbe, params, "")
}

// ProbeSSH has the host's agent open SSH to a Linux guest's address and read its host key and banner, with no credential. The agent proves the
// address belongs to this VM first (the same rules as a remote desktop through the host). It answers the run to follow; the key it shows is the
// one the operator confirms, and the install and the clean-up send credentials only to a machine that shows it again.
func (s *Service) ProbeSSH(ctx context.Context, c access.Caller, hostID uuid.UUID, vmID, address string, port int) (uuid.UUID, error) {
	h, err := s.host(ctx, c, hostID)
	if err != nil {
		return uuid.Nil, err
	}
	v, err := s.inventoryVM(ctx, h.id, vmID)
	if err != nil {
		return uuid.Nil, err
	}
	if code := stateRefusal(v.state); code != "" {
		return uuid.Nil, refusal(code)
	}
	f := apperr.Fields{}
	_, perr := netip.ParseAddr(address)
	f.Check(perr == nil && len(address) <= 64, "sshAddress", "Enter the machine's address as numbers, without a port.")
	f.Check(port == 0 || (port >= 1 && port <= 65535 && port != 2179), "sshPort", "Enter a port from 1 to 65535.")
	if err := f.Err(); err != nil {
		return uuid.Nil, err
	}
	p := map[string]any{"vmId": v.id, "sshAddress": address}
	if port != 0 {
		p["sshPort"] = port
	}
	raw, _ := json.Marshal(p)
	return s.jobs.Run(ctx, c, h.id, actionSSHProbe, raw, "")
}

// guestOS is the kind of guest a request is for: Windows when it says nothing.
func guestOS(os string) (string, error) {
	switch os {
	case "", hvaccess.GuestOSWindows:
		return hvaccess.GuestOSWindows, nil
	case hvaccess.GuestOSLinux:
		return hvaccess.GuestOSLinux, nil
	}
	return "", apperr.Invalid("os", "Choose Windows or Linux.")
}

// CheckInput is a request to check a VM with the guest's account. OS is Windows when empty; for Linux, SSH says how to get in.
type CheckInput struct {
	// WebSession is the signed-in session that asks, for a saved account's use.
	WebSession uuid.UUID
	Host       uuid.UUID
	VMID       string
	ServerURL  string
	OS         string
	Account    Account
	SSH        *SSH
}

// Check starts the preflight: with the account typed, can the VM reach the server, is an agent there, is PowerShell Direct ready. It changes
// nothing in the guest and mints no token. It answers the run to follow.
func (s *Service) Check(ctx context.Context, c access.Caller, in CheckInput) (uuid.UUID, error) {
	defer in.Account.Password.Zero()
	defer in.SSH.zero()
	h, err := s.host(ctx, c, in.Host)
	if err != nil {
		return uuid.Nil, err
	}
	os, err := guestOS(in.OS)
	if err != nil {
		return uuid.Nil, err
	}
	if err := s.useAccount(ctx, c, h, os, in.VMID, in.WebSession, &in.Account, in.SSH); err != nil {
		return uuid.Nil, err
	}
	if os == hvaccess.GuestOSLinux {
		err = validLinux(in.Account, in.SSH)
	} else {
		err = validAccount(in.Account)
	}
	if err != nil {
		return uuid.Nil, err
	}
	addr, err := s.address(in.ServerURL)
	if err != nil {
		return uuid.Nil, err
	}
	v, err := s.inventoryVM(ctx, h.id, in.VMID)
	if err != nil {
		return uuid.Nil, err
	}
	if code := stateRefusal(v.state); code != "" {
		return uuid.Nil, refusal(code)
	}
	if err := s.refuseOpenInstall(ctx, h.id, v.id); err != nil {
		return uuid.Nil, err
	}
	if ref, online, err := s.linkedOnline(ctx, h.id, v.id); err != nil {
		return uuid.Nil, err
	} else if ref != nil && online {
		return uuid.Nil, refusalWith("already_installed", map[string]string{"device": ref.Name})
	}
	action, params := checkParams(os, v.id, addr, s.alsoURLs(ctx, addr.URL), in.Account, in.SSH)
	raw, err := json.Marshal(params)
	if err != nil {
		return uuid.Nil, err
	}
	defer clear(raw)
	return s.jobs.Run(ctx, c, h.id, action, raw, "")
}

// InstallInput is a request to install the agent. The computer joins the host's site, and an empty account is the saved one.
type InstallInput struct {
	WebSession uuid.UUID
	Host       uuid.UUID
	VMID       string
	CheckRun   uuid.UUID
	ServerURL  string
	// OS is Windows when empty; for Linux, SSH says how to get in.
	OS      string
	Account Account
	SSH     *SSH
}

// checked verifies, as the caller, that the run is a green preflight of this VM on this host made lately.
func (s *Service) checked(ctx context.Context, c access.Caller, h *hostRow, vmID, os string, run uuid.UUID) error {
	res, err := s.jobs.Result(ctx, c, run)
	if err != nil {
		return refusal("guest_not_ready")
	}
	want := actionPreflight
	if os == hvaccess.GuestOSLinux {
		want = actionSSHPreflight
	}
	if res.Device != h.id || res.Action != want || !res.Done || !res.OK || res.FinishedAt == nil || s.now().Sub(*res.FinishedAt) > CheckFresh {
		return apperr.Conflict("check_needed", "Check the virtual machine first. The check is valid for five minutes.")
	}
	var r install.PreflightResult
	if err := json.Unmarshal(res.Data, &r); err != nil || !r.OK || r.VMID != vmID || r.OS != os {
		if err == nil && !r.OK && failureCode.MatchString(r.Code) {
			return refusalWith(r.Code, map[string]string{"step": cleanText(r.Step, 40), "address": cleanText(r.Address, 280)})
		}
		return apperr.Conflict("check_needed", "Check the virtual machine first. The check is valid for five minutes.")
	}
	return nil
}

// Install starts the install: the checks, the open-install guard, the token, and the host's journaled operation. The caller has passed
// step-up. It answers the install, which the dialog follows. Nothing is written in the guest unless the check was green, and the token is
// minted after it.
func (s *Service) Install(ctx context.Context, c access.Caller, in InstallInput) (*Install, error) {
	defer in.Account.Password.Zero()
	defer in.SSH.zero()
	h, err := s.host(ctx, c, in.Host)
	if err != nil {
		return nil, err
	}
	os, err := guestOS(in.OS)
	if err != nil {
		return nil, err
	}
	if err := s.useAccount(ctx, c, h, os, in.VMID, in.WebSession, &in.Account, in.SSH); err != nil {
		return nil, err
	}
	if os == hvaccess.GuestOSLinux {
		err = validLinux(in.Account, in.SSH)
	} else {
		err = validAccount(in.Account)
	}
	if err != nil {
		return nil, err
	}
	addr, err := s.address(in.ServerURL)
	if err != nil {
		return nil, err
	}
	v, err := s.inventoryVM(ctx, h.id, in.VMID)
	if err != nil {
		return nil, err
	}
	// The computer joins the host's own site, and the caller must be allowed to enroll computers there: checked here, and again by the
	// token's own service and by the enrollment hook.
	siteID := h.site
	if err := c.Require(rbac.PermEnrollManage, rbac.Site(h.org, siteID)); err != nil {
		return nil, err
	}
	if code := stateRefusal(v.state); code != "" {
		return nil, refusal(code)
	}
	if err := s.refuseOpenInstall(ctx, h.id, v.id); err != nil {
		return nil, err
	}
	if ref, online, err := s.linkedOnline(ctx, h.id, v.id); err != nil {
		return nil, err
	} else if ref != nil && online {
		return nil, refusalWith("already_installed", map[string]string{"device": ref.Name})
	}
	if err := s.checked(ctx, c, h, v.id, os, in.CheckRun); err != nil {
		return nil, err
	}

	id := uuid.New()
	x := &Install{ID: id, OrganizationID: h.org, SiteID: h.site, HostID: h.id, HostName: h.name, VMID: v.id, VMName: v.name, OS: os,
		State: hvaccess.InstallStatePending, OperatorID: c.Principal.UserID, Mine: true}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hvinstall:"+h.id.String()); err != nil {
			return err
		}
		if open, err := installOpen(ctx, tx, h.id, v.id); err != nil {
			return err
		} else if open {
			return refusal("already_running")
		}
		var busy bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations WHERE (device_id = $1 OR $1 = ANY (peer_device_ids)) AND lower(vm_id) = $2 AND settled_at IS NULL)`,
			h.id, v.id).Scan(&busy); err != nil {
			return err
		}
		if busy {
			return refusal("vm_busy")
		}
		// A Linux install keeps where it went and the key the operator confirmed, so that a clean-up goes to the same machine and no other. The
		// address and key are not secrets.
		detail := map[string]any{}
		if os == hvaccess.GuestOSLinux {
			detail = map[string]any{"address": in.SSH.Address, "port": sshPortOf(in.SSH), "hostKeyFingerprint": in.SSH.HostKey}
		}
		_, err := tx.Exec(ctx, `INSERT INTO hyperv_agent_installs (id, organization_id, site_id, host_device_id, vm_id, vm_name, os, state, operator_id, detail)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', $8, $9)`, id, h.org, h.site, h.id, v.id, v.name, os, c.Principal.UserID, detail)
		if database.IsUniqueViolation(err) {
			return refusal("already_running")
		}
		if err != nil {
			return err
		}
		x.CreatedAt, x.UpdatedAt = s.now(), s.now()
		return nil
	})
	if err != nil {
		return nil, err
	}
	// The token is minted for the site the caller chose, with the caller's own right. A failure from here on ends the install, and so
	// revokes what was made.
	tokenID, secret, err := s.tokens.CreateInstallToken(ctx, c, siteID, "Hyper-V install of "+v.name, 0)
	if err != nil {
		s.failNow(ctx, c, x, codeOf(err, "install_failed"))
		return nil, err
	}
	x.tokenID = &tokenID
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET token_id = $2, updated_at = now() WHERE id = $1`, id, tokenID)
		return err
	}); err != nil {
		// The token is not on the row, so the row cannot revoke it: this call does.
		_ = s.db.InTx(context.WithoutCancel(ctx), database.System, func(tx pgx.Tx) error { return revokeToken(ctx, tx, &tokenID) })
		s.failNow(ctx, c, x, "install_failed")
		return nil, err
	}
	start, params := startParams(os, v, id, addr, in.Account, in.SSH, secret)
	raw, err := json.Marshal(params)
	if err != nil {
		s.failNow(ctx, c, x, "install_failed")
		return nil, err
	}
	defer clear(raw)
	if _, err := s.jobs.Run(ctx, c, h.id, start, raw, start+":"+v.name); err != nil {
		s.failNow(ctx, c, x, codeOf(err, "install_failed"))
		return nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET state = 'starting', operation_id = $2, updated_at = now() WHERE id = $1 AND state = 'pending'`, id, id); err != nil {
			return err
		}
		x.State = hvaccess.InstallStateStarting
		return s.auditInstall(ctx, tx, c.Actor, hvaccess.AuditAgentInstallStart, x, map[string]any{"siteId": siteID.String(), "sourceAddress": addrText(c)})
	})
	if err != nil {
		return nil, err
	}
	return s.Get(ctx, c, id)
}

// sshPortOf is the port the install goes to: the one typed, or 22.
func sshPortOf(x *SSH) int {
	if x.Port == 0 {
		return 22
	}
	return x.Port
}

func addrText(c access.Caller) string {
	if c.Actor.SourceIP.IsValid() {
		return c.Actor.SourceIP.String()
	}
	return ""
}

// failNow ends an install that could not be started, in a transaction of its own: the row is failed, the token revoked and one audit row
// written. It never fails the caller's answer: what went wrong is already being returned.
func (s *Service) failNow(ctx context.Context, c access.Caller, x *Install, code string) {
	err := s.db.InTx(context.WithoutCancel(ctx), database.System, func(tx pgx.Tx) error {
		cur, err := s.loadForUpdate(ctx, tx, x.ID)
		if err != nil || cur == nil {
			return err
		}
		return s.end(ctx, tx, c.Actor, cur, hvaccess.InstallStateFailed, code, false)
	})
	if err != nil {
		s.log.Error("agentinstall: ending an install that could not start", "install", x.ID, "err", err)
	}
}

// Cancel ends an install before it enrolled: the token is revoked and the install marked canceled. The guest's installer fails to enroll
// and its own timers remove what was written. The person who started it may cancel it, and so may anyone with hyperv.manage at the host.
// No credential is needed.
func (s *Service) Cancel(ctx context.Context, c access.Caller, id uuid.UUID) (*Install, error) {
	x, err := s.Get(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if !x.Mine && !c.Can(rbac.PermHyperVManage, rbac.Site(x.OrganizationID, x.SiteID)) {
		return nil, apperr.Forbidden()
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		cur, err := s.loadForUpdate(ctx, tx, id)
		if err != nil || cur == nil {
			return err
		}
		if cur.State != hvaccess.InstallStatePending && cur.State != hvaccess.InstallStatePreflight && cur.State != hvaccess.InstallStateStarting && cur.State != hvaccess.InstallStateInstalling {
			return apperr.Conflict("not_cancelable", "This install has enrolled or ended, so there is nothing to cancel.")
		}
		return s.end(ctx, tx, c.Actor, cur, hvaccess.InstallStateCanceled, "", true)
	})
	if err != nil {
		return nil, err
	}
	return s.Get(ctx, c, id)
}

// CleanupInput is a request to clean up what an install left in the guest.
type CleanupInput struct {
	ID      uuid.UUID
	Account Account
	// SSH, for a Linux install, holds only the secrets: where it went and the key it was confirmed with are the install's own.
	SSH *SSH
	// Confirm is "cleanup:<vmName>".
	Confirm string
}

// Cleanup removes only this install's leftovers from the guest, by its install ID, with the account typed again: never a working agent.
// It is offered after a failure or a cancel. The caller has passed step-up. It answers the run to follow.
func (s *Service) Cleanup(ctx context.Context, c access.Caller, in CleanupInput) (uuid.UUID, error) {
	defer in.Account.Password.Zero()
	defer in.SSH.zero()
	x, err := s.Get(ctx, c, in.ID)
	if err != nil {
		return uuid.Nil, err
	}
	if err := c.Require(rbac.PermHyperVManage, rbac.Site(x.OrganizationID, x.SiteID)); err != nil {
		return uuid.Nil, err
	}
	if in.Account.UseAD {
		// Nothing is opened for a clean-up that is not offered.
		if x.Open || !x.CleanupOffered {
			return uuid.Nil, apperr.Conflict("cleanup_not_offered", "There is nothing to clean up for this install.")
		}
		if err := s.useADAccount(ctx, c, x.HostID, x.OrganizationID, x.SiteID, x.OS, x.VMID, &in.Account, nil); err != nil {
			return uuid.Nil, err
		}
	}
	linux := x.OS == hvaccess.GuestOSLinux
	if linux {
		// The clean-up goes where the install went, to the key that was confirmed then.
		if in.SSH == nil {
			in.SSH = &SSH{}
		}
		in.SSH.Address, _ = x.detail["address"].(string)
		in.SSH.HostKey, _ = x.detail["hostKeyFingerprint"].(string)
		if p, ok := x.detail["port"].(float64); ok {
			in.SSH.Port = int(p)
		}
		err = validLinux(in.Account, in.SSH)
	} else {
		err = validAccount(in.Account)
	}
	if err != nil {
		return uuid.Nil, err
	}
	f := apperr.Fields{}
	f.Check(in.Confirm == "cleanup:"+x.VMName, "confirm", "Confirm by typing exactly: cleanup:"+x.VMName)
	if err := f.Err(); err != nil {
		return uuid.Nil, err
	}
	if x.Open || !x.CleanupOffered {
		return uuid.Nil, apperr.Conflict("cleanup_not_offered", "There is nothing to clean up for this install.")
	}
	action, params := cleanupParams(x, in.Account, in.SSH)
	raw, err := json.Marshal(params)
	if err != nil {
		return uuid.Nil, err
	}
	defer clear(raw)
	run, err := s.jobs.Run(ctx, c, x.HostID, action, raw, action+":"+x.VMName)
	if err != nil {
		return uuid.Nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.auditInstall(ctx, tx, c.Actor, hvaccess.AuditAgentInstallCleanup, x, map[string]any{"run": run.String()})
	})
	return run, err
}

// GuardVM is the refusal of a change that would end a VM's run while an install is open in it: turning it off, resetting it, deleting it
// (jobs.VMGuard, for the actions that set EndsVM).
func (s *Service) GuardVM(ctx context.Context, tx pgx.Tx, host uuid.UUID, vmID, action string) error {
	open, err := installOpen(ctx, tx, host, vmID)
	if err != nil {
		return err
	}
	if open {
		return refusal("agent_install_running")
	}
	return nil
}

// installOpen says an install is open in the VM: one that holds it (the open states).
func installOpen(ctx context.Context, tx pgx.Tx, host uuid.UUID, vmID string) (bool, error) {
	var open bool
	err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_agent_installs WHERE host_device_id = $1 AND vm_id = $2
		AND state IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval'))`, host, strings.ToLower(vmID)).Scan(&open)
	return open, err
}

// refuseOpenInstall is already_running when an install is open in the VM. It is asked before anything that would find the install's own
// journal entry in the way (the VM is busy with it: vm_busy would name the install as a stranger's operation).
func (s *Service) refuseOpenInstall(ctx context.Context, host uuid.UUID, vmID string) error {
	var open bool
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		open, err = installOpen(ctx, tx, host, vmID)
		return err
	}); err != nil {
		return err
	}
	if open {
		return refusal("already_running")
	}
	return nil
}
