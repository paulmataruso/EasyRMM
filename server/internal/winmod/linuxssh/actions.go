// Package linuxssh is the catalog of the Linux SSH module (ADR-0102): sshd's status and settings, the authorized_keys
// of each account, and the host keys and user key pairs, with their backup in the keystore. Every action is native
// (agent/sshmgr, capability native.linux_ssh.v1) and runs on a Linux computer only.
//
// The agent receives the action's name as the parameter action (added by the server; a caller cannot send it), beside the parameters declared here.
// A change to sshd or a host key opens a change (package changes): the host arms a revert before anything is altered,
// and a person keeps the change or lets the host put it back.
package linuxssh

import (
	"encoding/json"
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// ChangeModule is the module name of the module's changes (device_changes.module).
const ChangeModule = "linux_ssh"

// ParamAction is the parameter the server adds to name the action to the agent's handler.
const ParamAction = "action"

// Action names (without the module prefix).
const (
	ActStatus            = "status"
	ActUsers             = "users"
	ActSessions          = "sessions"
	ActConfigPreview     = "config_preview"
	ActConfigApply       = "config_apply"
	ActServiceRestart    = "service_restart"
	ActAuthKeyAdd        = "authkey_add"
	ActAuthKeyRemove     = "authkey_remove"
	ActHostKeyBackup     = "hostkey_backup"
	ActHostKeyRegenerate = "hostkey_regenerate"
	ActHostKeyRestore    = "hostkey_restore"
	ActUserKeyGenerate   = "userkey_generate"
	ActUserKeyBackup     = "userkey_backup"
	ActUserKeyRestore    = "userkey_restore"
)

// Name is the catalog name of an action.
func Name(action string) string { return string(modules.LinuxSSH) + "." + action }

var (
	accountName = regexp.MustCompile(`^[a-z_][a-z0-9_.-]{0,31}$`)
	// userList is a list of account or group names for AllowUsers and the like: names, patterns and user@host.
	userList     = regexp.MustCompile(`^[A-Za-z0-9_.@*?!:-]+( [A-Za-z0-9_.@*?!:-]+)*$`)
	portList     = regexp.MustCompile(`^[0-9]{1,5}(,[0-9]{1,5}){0,7}$`)
	listenList   = regexp.MustCompile(`^[A-Za-z0-9.:\[\]_-]+(,[A-Za-z0-9.:\[\]_-]+){0,7}$`)
	methodList   = regexp.MustCompile(`^[a-z-]+(,[a-z-]+)*(:[a-z-]+(,[a-z-]+)*)*( [a-z-]+(,[a-z-]+)*(:[a-z-]+(,[a-z-]+)*)*)*$`)
	maxStartups  = regexp.MustCompile(`^[0-9]{1,4}(:[0-9]{1,3}:[0-9]{1,4})?$`)
	lineID       = regexp.MustCompile(`^[A-Za-z0-9_-]{8,64}$`)
	hostKeyPath  = regexp.MustCompile(`^/[A-Za-z0-9_./-]{1,200}/ssh_host_[a-z0-9_]+_key$`)
	pairName     = regexp.MustCompile(`^id_(ed25519|rsa|ecdsa)(_sk)?$`)
	keyTypes     = []string{"ed25519", "ecdsa", "rsa"}
	windowParam  = winmod.Param{Name: winmod.ParamWindow, Type: winmod.Int, Min: 300, Max: 1800}
	opIDParam    = winmod.Param{Name: winmod.ParamOpID, Type: winmod.GUID, Required: true}
	computerName = winmod.Param{Name: "computer", Type: winmod.Name, Required: true, Max: 253}
)

// Settings are the sshd settings the console may change, and how each is checked. "default" removes the setting from
// EasyRMM's drop-in; an empty text does the same for a list. Ciphers, key exchange, MACs, host key lines, Subsystem and
// PermitEmptyPasswords are read-only (ADR-0102 section 4.5).
func settingParams() []winmod.Param {
	enum := func(name string, values ...string) winmod.Param {
		return winmod.Param{Name: name, Type: winmod.Enum, Values: append([]string{"default"}, values...)}
	}
	list := func(name string) winmod.Param {
		return winmod.Param{Name: name, Type: winmod.Text, Max: 1024, AllowEmpty: true, Pattern: userList}
	}
	return []winmod.Param{
		{Name: "ports", Type: winmod.Text, Max: 64, Pattern: portList},
		{Name: "listenAddress", Type: winmod.Text, Max: 512, AllowEmpty: true, Pattern: listenList},
		enum("addressFamily", "any", "inet", "inet6"),
		enum("permitRootLogin", "yes", "no", "prohibit-password", "forced-commands-only"),
		enum("pubkeyAuthentication", "yes", "no"),
		enum("passwordAuthentication", "yes", "no"),
		enum("kbdInteractiveAuthentication", "yes", "no"),
		{Name: "authenticationMethods", Type: winmod.Text, Max: 256, AllowEmpty: true, Pattern: methodList},
		{Name: "maxAuthTries", Type: winmod.Int, Min: 3, Max: 10},
		{Name: "loginGraceTime", Type: winmod.Int, Min: 10, Max: 600},
		{Name: "maxSessions", Type: winmod.Int, Min: 1, Max: 1000},
		{Name: "maxStartups", Type: winmod.Text, Max: 32, Pattern: maxStartups},
		{Name: "clientAliveInterval", Type: winmod.Int, Min: 0, Max: 3600},
		{Name: "clientAliveCountMax", Type: winmod.Int, Min: 0, Max: 100},
		enum("x11Forwarding", "yes", "no"),
		enum("allowAgentForwarding", "yes", "no"),
		enum("allowTcpForwarding", "yes", "no", "local", "remote"),
		enum("permitTunnel", "yes", "no", "point-to-point", "ethernet"),
		enum("gatewayPorts", "yes", "no", "clientspecified"),
		list("allowUsers"), list("denyUsers"), list("allowGroups"), list("denyGroups"),
		enum("useDNS", "yes", "no"),
		enum("printMotd", "yes", "no"),
		enum("logLevel", "QUIET", "FATAL", "ERROR", "INFO", "VERBOSE", "DEBUG"),
	}
}

// settingNames are the names of settingParams, which a hardening drop-in's key may collide with.
var settingToSSHD = map[string]string{
	"ports": "Port", "listenAddress": "ListenAddress", "addressFamily": "AddressFamily", "permitRootLogin": "PermitRootLogin",
	"pubkeyAuthentication": "PubkeyAuthentication", "passwordAuthentication": "PasswordAuthentication",
	"kbdInteractiveAuthentication": "KbdInteractiveAuthentication", "authenticationMethods": "AuthenticationMethods",
	"maxAuthTries": "MaxAuthTries", "loginGraceTime": "LoginGraceTime", "maxSessions": "MaxSessions", "maxStartups": "MaxStartups",
	"clientAliveInterval": "ClientAliveInterval", "clientAliveCountMax": "ClientAliveCountMax", "x11Forwarding": "X11Forwarding",
	"allowAgentForwarding": "AllowAgentForwarding", "allowTcpForwarding": "AllowTcpForwarding", "permitTunnel": "PermitTunnel",
	"gatewayPorts": "GatewayPorts", "allowUsers": "AllowUsers", "denyUsers": "DenyUsers", "allowGroups": "AllowGroups",
	"denyGroups": "DenyGroups", "useDNS": "UseDNS", "printMotd": "PrintMotd", "logLevel": "LogLevel",
}

// Actions returns the module's catalog entries. Their Prepare belongs to the service, which Wire gives its parts.
func (s *Service) Actions() []winmod.Action {
	base := func(name, label string) winmod.Action {
		return winmod.Action{
			Module: modules.LinuxSSH, Name: Name(name), Label: label, Version: 1,
			Native: agentproto.NativeLinuxSSH, Platform: "linux", Requires: []string{agentproto.CapNativeLinuxSSH},
			OfferedWithoutRole: true,
			Timeout:            60, Keep: time.Hour, Prepare: s.prepareAction(name),
		}
	}
	read := func(name, label string, decode func(json.RawMessage) (json.RawMessage, error)) winmod.Action {
		a := base(name, label)
		a.Permission, a.Decode = rbac.PermDeviceView, decode
		return a
	}
	write := func(name, label string, decode func(json.RawMessage) (json.RawMessage, error)) winmod.Action {
		a := base(name, label)
		a.Permission, a.Decode, a.Changes, a.Keep = rbac.PermDeviceHarden, decode, true, 7*24*time.Hour
		return a
	}

	status := read(ActStatus, "Read sshd and its settings", winmod.Typed[Status]())
	status.Freshness = 5 * time.Minute
	status.Timeout = 60

	users := read(ActUsers, "List accounts and their SSH keys", winmod.Typed[Users]())
	users.Freshness = 5 * time.Minute
	users.Params = []winmod.Param{{Name: "fromUid", Type: winmod.Int, Min: 0, Max: 4294967295}}

	sessions := read(ActSessions, "List SSH sessions", winmod.Typed[Sessions]())

	// A preview reads and writes nothing under /etc; it is a "write" of the module's only in that the console may
	// send it with the same parameters an apply will carry. The server records it as the change's preview.
	preview := read(ActConfigPreview, "Preview an sshd change", winmod.Typed[Preview]())
	preview.Permission = rbac.PermDeviceHarden
	preview.Timeout = 120
	preview.Params = append([]winmod.Param{opIDParam, windowParam}, settingParams()...)
	preview.Check = checkSettings

	apply := write(ActConfigApply, "Change sshd settings", winmod.Typed[Applied]())
	apply.Destructive, apply.Subject, apply.SubjectIsDeviceName = true, "computer", true
	apply.Timeout = 180
	apply.Params = append([]winmod.Param{opIDParam, windowParam, computerName}, settingParams()...)
	apply.Check = checkSettings
	apply.Guard = guardHardening
	apply.Change = &winmod.ChangeSpec{Module: ChangeModule, NeedPreview: true, Ignore: specIgnore}
	apply.Invalidates = []string{Name(ActStatus)}

	restart := write(ActServiceRestart, "Restart sshd", winmod.Typed[Restarted]())
	restart.Confirm, restart.Subject, restart.SubjectIsDeviceName = true, "computer", true
	restart.Params = []winmod.Param{computerName}
	restart.Invalidates = []string{Name(ActStatus)}

	add := write(ActAuthKeyAdd, "Add an authorized key", winmod.Typed[AuthKeyChanged]())
	add.Destructive, add.Subject = true, "user"
	add.Params = []winmod.Param{
		{Name: "user", Type: winmod.Text, Required: true, Max: 32, Pattern: accountName},
		{Name: "key", Type: winmod.Text, Required: true, Max: 8192, Check: CheckAuthorizedLine},
	}
	add.Invalidates = []string{Name(ActUsers)}

	remove := write(ActAuthKeyRemove, "Remove an authorized key", winmod.Typed[AuthKeyChanged]())
	remove.Confirm, remove.Subject = true, "user"
	remove.Params = []winmod.Param{
		{Name: "user", Type: winmod.Text, Required: true, Max: 32, Pattern: accountName},
		{Name: "keyId", Type: winmod.Text, Required: true, Max: 64, Pattern: lineID},
		// Sent after the person typed the confirmation for the last administrator key: the agent refuses that removal
		// (last_admin_key) without it.
		{Name: "confirmLastKey", Type: winmod.Bool},
	}
	remove.Invalidates = []string{Name(ActUsers)}

	backup := write(ActHostKeyBackup, "Back up the host keys", withoutSealed[Sealed](stripSealed))
	backup.SealsCredential = true
	backup.Timeout = 120

	regen := write(ActHostKeyRegenerate, "Make new host keys", withoutSealed[Applied](stripApplied))
	regen.Destructive, regen.Subject, regen.SubjectIsDeviceName = true, "computer", true
	regen.SealsCredential = true
	regen.Timeout = 180
	// A host key is made again as the same kind of key at the same place: the agent reads the type and size from the
	// key it replaces.
	regen.Params = []winmod.Param{opIDParam, windowParam, computerName,
		{Name: "path", Type: winmod.Text, Required: true, Max: 255, Pattern: hostKeyPath}}
	regen.Change = &winmod.ChangeSpec{Module: ChangeModule, Ignore: specIgnore}
	regen.Invalidates = []string{Name(ActStatus)}

	restore := write(ActHostKeyRestore, "Put a backed-up host key back", winmod.Typed[Restored]())
	restore.Destructive, restore.Subject, restore.SubjectIsDeviceName = true, "computer", true
	restore.Timeout = 180
	restore.Params = []winmod.Param{opIDParam, windowParam, computerName,
		{Name: "keyId", Type: winmod.GUID, Required: true}}
	restore.Change = &winmod.ChangeSpec{Module: ChangeModule, Ignore: specIgnore}
	restore.Invalidates = []string{Name(ActStatus)}

	gen := write(ActUserKeyGenerate, "Make a key pair for an account", withoutSealed[Generated](stripGenerated))
	gen.Confirm, gen.Subject = true, "user"
	gen.SealsCredential = true
	gen.Params = []winmod.Param{
		{Name: "user", Type: winmod.Text, Required: true, Max: 32, Pattern: accountName},
		{Name: "type", Type: winmod.Enum, Values: keyTypes},
		{Name: "bits", Type: winmod.Int, Min: 0, Max: 8192},
		{Name: "comment", Type: winmod.Text, Max: 80, AllowEmpty: true},
		{Name: "backup", Type: winmod.Bool},
	}
	gen.Check = checkKeyBits
	gen.Invalidates = []string{Name(ActUsers)}

	ubackup := write(ActUserKeyBackup, "Back up an account's key pair", withoutSealed[Sealed](stripSealed))
	ubackup.SealsCredential = true
	ubackup.Params = []winmod.Param{
		{Name: "user", Type: winmod.Text, Required: true, Max: 32, Pattern: accountName},
		{Name: "name", Type: winmod.Text, Required: true, Max: 16, Pattern: pairName},
	}

	urestore := write(ActUserKeyRestore, "Put a backed-up key pair back", winmod.Typed[Restored]())
	urestore.Destructive, urestore.Subject = true, "user"
	urestore.Params = []winmod.Param{
		{Name: "user", Type: winmod.Text, Required: true, Max: 32, Pattern: accountName},
		{Name: "keyId", Type: winmod.GUID, Required: true},
	}
	urestore.Invalidates = []string{Name(ActUsers)}

	return []winmod.Action{status, users, sessions, preview, apply, restart, add, remove, backup, regen, restore, gen, ubackup, urestore}
}

// specIgnore are the parameters left out of a change specification: the typed confirmation, which only an apply
// carries, and the action name, which the server adds.
var specIgnore = []string{"computer", ParamAction}
