# ADR-0116: Windows agent tamper protection

* Status: Accepted (2026-12-17). Implemented: server side, and the Windows agent and MSI side (`agent/tamper`, `prepare-uninstall`, the `AgentPrepareUninstall` custom action). Built and unit-tested; the service lockdown, the uninstall key flag and the MSI custom action still need a run on a real Windows laptop as a standard user and as an administrator. Windows only; Linux is out of scope.
* Builds on: ADR-0053 (the uninstall report and notices), ADR-0056 (enrollment
  and the installer record), ADR-0069/0096/0097 (silent-agent, both-agents and
  watchdog recovery), ADR-0057 and the keystore (org secrets at rest),
  ADR-0007 (the audit log).

## Context
The agent is deployed to company-owned Windows laptops whose users may try to
remove it. A standard user already cannot: the service runs as SYSTEM, the
program folders allow only SYSTEM and Administrators, and the MSI is per-machine,
so stopping or removing it needs admin rights. A local administrator owns the
machine and cannot be fully stopped by a user-mode agent — Microsoft protects
Defender only from the kernel. So the goal is: a standard user cannot remove or
stop the agent; an administrator who tries finds it hard and leaves the program
present; and every attempt reaches the console at once.

This is tamper protection for a managed, consented, company-owned fleet. The
agent stays visible: the MeshAgent tray icon is left under the hidden-icons
overflow, and a documented, code-gated uninstall always exists. Nothing here
hides the running process from Task Manager or the service from `services.msc`;
only Programs & Features is hidden, with Windows' own supported flag.

## Decision

### Per-organization setting (server)
A new table `agent_protection_settings` (migration 00225):
`organization_id` (PK, FK organizations), `enabled bool not null default false`,
`uninstall_password_ct bytea` (the password, encrypted with the keystore, like
other org secrets), `pw_salt bytea`, `pw_updated_at timestamptz`,
`updated_at timestamptz`, `updated_by uuid`. RLS as the other per-org tables.

The owner/org admin sets, in the org's settings page:
* **Tamper protection** on/off.
* **Uninstall password** — one static password per organization (the owner's
  choice; weaker than per-device codes, since a leak works org-wide — noted in
  the UI). Setting or changing it needs step-up and is audited
  (`agent_protection.password_set`), never logged in plaintext. Viewing the
  current password needs step-up and is audited (`agent_protection.password_reveal`).

The server stores the plaintext only keystore-encrypted (for display and
rotation). It derives a verifier the agent can check offline:
`argon2id(password, salt)` with fixed params (time=1, memory=64MiB, threads=4,
32-byte key) — reuse `golang.org/x/crypto/argon2` if already vendored, else the
project's existing password hash; pick one and record it here. The server never
sends the plaintext to the endpoint.

### Protocol (internal/agentproto)
Add to `HeartbeatResponse`:
```go
// TamperProtection is the organization's Windows tamper-protection state
// (ADR-0116); nil means off. Non-Windows agents ignore it.
TamperProtection *TamperProtection `json:"tamperProtection,omitempty"`
```
```go
type TamperProtection struct {
    Enabled       bool   `json:"enabled"`
    // UninstallHash is argon2id(password, Salt); the agent verifies a typed
    // code against it offline. Empty when no password is set.
    UninstallHash string `json:"uninstallHash,omitempty"` // base64
    Salt          string `json:"salt,omitempty"`          // base64
    Params        string `json:"params,omitempty"`        // "argon2id$t=1,m=65536,p=4,k=32"
}
```
Add a tamper report the agent sends (new endpoint `POST /api/v1/agents/tamper`,
device-signed like the heartbeat; the existing `Uninstalled` stays as is and the
server treats it as one tamper kind):
```go
type TamperReport struct {
    Kind  string `json:"kind"`  // see KindTamper* below
    At    string `json:"at"`    // RFC3339
    Detail string `json:"detail,omitempty"` // e.g. "EasyRMMAgent start type set to Disabled"
    Actor  string `json:"actor,omitempty"`  // best effort from the Security log; often empty
}
const (
    TamperServiceStopped  = "service_stopped"
    TamperServiceDisabled = "service_disabled"
    TamperServiceDeleted  = "service_deleted"
    TamperProtectionReverted = "protection_reverted" // DACL or ARP flag put back by hand
    TamperUninstallBlocked   = "uninstall_blocked"   // uninstall attempted without a valid code
)
```

### Alert (server)
New alert kind `KindAgentTamper = "agent_tamper"` in monitoring/policies.go,
belonging to no policy (opened and resolved by the agents service, like
`repair_failed`): add it to the `NOT IN (...)` auto-resolve guard in
evaluate.go. The tamper endpoint opens or refreshes the alert with the kind,
time, detail and actor; it resolves when the agent next checks in healthy with
protection intact for a grace period. The existing `agent_uninstalled` notice
stays; an unsanctioned uninstall also opens `agent_tamper`.

### Service lockdown (agent, Windows)
When `TamperProtection.Enabled`, the agent (running as SYSTEM) sets a protected
DACL on both the `EasyRMMAgent` and the MeshAgent (`Mesh Agent`) services:
* SYSTEM: full control.
* Administrators: read only — `SERVICE_QUERY_CONFIG | SERVICE_QUERY_STATUS |
  SERVICE_ENUMERATE_DEPENDENTS | SERVICE_INTERROGATE | READ_CONTROL`. No
  `SERVICE_STOP`, `SERVICE_CHANGE_CONFIG`, `SERVICE_PAUSE_CONTINUE` or `DELETE`.
* Set it PROTECTED (no inheritance), via `SetNamedSecurityInfo(SE_SERVICE,...)`
  or `SetServiceObjectSecurity`. Reuse the SDDL/DACL helpers already in
  `agent/host/system_windows.go`.
An administrator thus gets "access denied" from `sc stop`, `sc delete`,
Services.msc and `net stop`. Taking ownership to undo it is possible but
deliberate, and when the agent next runs it re-applies the DACL and reports
`protection_reverted`. When protection is disabled, restore the default service
DACL. The agent itself (SYSTEM) keeps full control throughout, so the host
updater, the watchdog and self-update still work.

### Detection and reporting (agent, Windows)
On start and on a cadence (a few minutes), when protection is enabled, the agent
checks the two services' start type, run state and DACL, and the ARP flag. If
any was changed by hand (start type not Automatic, DACL opened, ARP flag
cleared, a service missing) it re-applies and sends the matching `TamperReport`.
The existing `reportUninstalled` path also sends a report. Best-effort actor
from the Security event log (4674/7034/7036/4798) — leave empty when unknown.

### Code-gated uninstall (agent + MSI, Windows)
* CLI: `easyrmm-agent uninstall` requires `--code <password>` when protection is
  enabled. The agent hashes the code with the stored salt/params and compares to
  the stored `UninstallHash` (persisted 0600 in the protected state dir from the
  last heartbeat). A wrong or missing code refuses and sends
  `TamperUninstallBlocked`. A correct code unlocks the service DACLs (the service
  runs as SYSTEM; if stopped, a one-shot SYSTEM scheduled task resets them) and
  proceeds with the normal teardown, reporting the uninstall as instructed.
* MSI: `msiexec /x` (and any future Modify) requires a public property
  `UNINSTALLCODE`; a deferred, no-impersonate (SYSTEM) custom action verifies it
  against the stored hash, and on success resets the service DACLs before
  `RemoveServices`. Without a valid code the uninstall aborts with a clear
  message. A server-driven uninstall (the console's own remove) carries an
  internal authorization and is never blocked.

### Hide from Programs & Features (MSI)
Set `ARPSYSTEMCOMPONENT=1` so the agent does not appear in Programs & Features,
and set the `SystemComponent=1` DWORD under the product's uninstall key as a
backstop. `ARPNOMODIFY`/`ARPNOREPAIR` already set. Upgrades keep working through
the fixed `UpgradeCode`. The MeshAgent tray icon is left as is.

## Consequences
* A standard user cannot remove, stop or disable the agent, and does not see it
  in Programs & Features. (To be proven on a real laptop as a standard user.)
* An administrator is denied the easy routes and can only remove it with the org
  uninstall code, or by deliberately taking service ownership — which the agent
  reverts and reports.
* A static per-org password is a shared secret: if it leaks it works on every
  device in the org. The design keeps room for per-device codes later (a second
  verifier keyed by device) without a protocol change beyond another hash.
* Nothing here resists re-imaging the disk or a kernel-mode attacker; that is
  BitLocker + firmware password + Secure Boot, outside this ADR.

## Testing
* Agent unit tests for the DACL round-trip (lock, read-back denies stop/delete
  for an Administrators token, unlock restores), the ARP flag, and the code
  verify (right/wrong/missing). Gate the privileged ones behind the existing
  Windows integration build tag; run on the Windows CI runners.
* Server unit + integration tests for the settings CRUD with step-up and audit,
  the heartbeat carrying the verifier (never the plaintext), the tamper endpoint
  opening/resolving `agent_tamper`, and the uninstall report still working.
* Web unit tests for the settings panel (toggle, set/rotate/reveal with step-up).
* Real-machine proof (after release): standard user blocked; admin blocked
  without the code; admin uninstall with the code succeeds; a hand stop/disable
  is reverted and raises `agent_tamper`; the agent is gone from Programs &
  Features but the tray icon remains.

## Server-side decisions (recorded at build)
* Verifier: `argon2id` straight from `golang.org/x/crypto/argon2` with the params above (the login hasher's
  encoding carries its own random salt and costs, so it cannot give a separate hash and salt). It is derived
  once when the password is set and stored in `uninstall_hash`; the heartbeat never derives it.
* The password is sealed with the server's secrets sealer (AES-256-GCM, bound to the organization), the same
  one that seals integration credentials, not the per-organization credential keystore, which needs an
  unsealed vault and a reason for every read.
* The agent endpoint is `POST /api/agent/v1/tamper` (`agentproto.PathTamper`), beside the heartbeat.
* An organization cannot switch protection on before a password exists.
* An `agent_tamper` alert resolves when the device has checked in for 15 minutes without a new report.
