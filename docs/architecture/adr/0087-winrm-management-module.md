# ADR-0087: WinRM Management Module

| Field      | Value                |
| ---------- | -------------------- |
| Status     | Accepted; implemented (checked 2026-12-03) |
| Date       | 2026-11-28           |
| Decided by | Decided in review    |

## Context

The EasyRMM platform manages Windows devices through the agent and MeshCentral
for remote desktop. For programmatic remote management (command execution, script
running, configuration), WinRM is the native Windows mechanism. Having the
platform able to enable and configure WinRM on managed devices gives operators a
standard, well-understood management channel alongside the agent.

Operators need to:
- See whether WinRM is configured on a device.
- Enable WinRM with the right transport, authentication and firewall rules.
- Disable WinRM when it is no longer needed.

## Decision

Add a **WinRM** non-role module (like NTP and BitLocker) to the Windows module
framework (ADR-0073). It is available on any Windows device with the agent.

### Actions

| Action           | Permission           | Description                              |
| ---------------- | -------------------- | ---------------------------------------- |
| `winrm.status`   | `device.view`        | Read WinRM service, listeners, auth, firewall |
| `winrm.enable`   | `device.configure`   | Enable WinRM with HTTP or HTTPS transport |
| `winrm.disable`  | `device.configure`   | Stop WinRM, remove listeners and firewall rules |

### winrm.status

A snapshot read (5-minute freshness, hourly schedule) that reports:
- Service state and startup type.
- Active listeners (transport, port, certificate thumbprint).
- Authentication methods enabled (Basic, Negotiate, Certificate, CredSSP, Kerberos).
- Service configuration (AllowUnencrypted, max connections).
- Firewall rules matching WinRM.

### winrm.enable

Configures WinRM with the chosen transport:
- **HTTP** (port 5985): enables Basic and Negotiate authentication.
- **HTTPS** (port 5986): uses an existing machine certificate or creates a
  self-signed one; enables Negotiate and Certificate authentication.

Both transports:
- Start the WinRM service and set it to Automatic.
- Create a firewall rule for Domain and Private profiles only.
- Set `AllowUnencrypted` to false.

Requires typed confirmation (`winrm.enable:<transport>`).

### winrm.disable

Stops the WinRM service, removes EasyRMM-created firewall rules and deletes
listeners. Requires typed confirmation with the device name.

### Relationship to hardening

The hardening module's WinRM check (`winrmBasicOff`) turns off Basic
authentication where it was enabled. This is a security hardening action that
operates on existing WinRM configuration. The WinRM management module is for
setting up and tearing down WinRM itself. They are complementary.

## Consequences

- Windows devices show a "WinRM" tab that reads configuration automatically.
- Operators can enable WinRM from the console without logging into the device.
- The module is registered in `server/internal/modules` as a non-role module.
