# fix/hyperv-relay-keepalive (rc.32 proof P-A)

## What changed (for the changelog)

- **Console and guest remote desktop sessions no longer end after 30 seconds.** The agent's watchdog (30 s) always ran out
  before the server's first ping (30 s after guacd connected). The server now pings the agent when the stream starts and then
  every 10 seconds (`LimitPingSeconds` 10), and the agent's watchdog is 45 seconds (`LimitAgentWatchdogSeconds`), more than four
  pings. The server's wait for an answer stays 15 s after a ping is due. The reaper's "no answer" age for an open row is now nine
  pings (90 s, as before).
- **A screen nobody touches no longer ends after about 15 seconds (guacd error 776).** guacd drops a client that sends it nothing
  for 15 s; the viewer's own ping is answered by the server and never reaches guacd. The server now sends guacd a `nop` (a
  Guacamole instruction that does nothing; present in guacd 1.6.0's libguac handler table next to `sync`) every 5 seconds.
- **A host account that is refused now ends `host_auth_failed`** (the proof's C2). The target closes its connection at once, the
  agent ends the stream, and guacd's error 523 arrived a moment later and lost the race, so the row said `agent_stream_closed`.
  A generic end now waits up to 2 s for guacd's own reason first.
- **`takesOver` names the session an open replaces** (also the person's own other window); the replaced session already ended
  `replaced`.
- **A guest whose network adapter is disabled answers `address_unknown` quickly.** The agent's proof of a guest address (two host
  reads and one ARP request) took longer than the server's 30 s setup timeout on the real host. It is now cut off after 12 s with
  `address_unknown`, and one ARP request waits 2 s, not 5. The server also refuses at once when the host's `console_info` found
  no address for the VM.
- **The server refuses guest targets that are not the VM's.** From the host's latest `console_info` (at most 10 minutes old):
  the host's own addresses (LAN, internal and NAT switch, IPv6) give `target_not_vm_address`, and so does any address the host
  did not find for the VM. Without a recent `console_info` the agent's own proof decides, as before.
- **`console_info` address order:** the IPv4 address of the default-route adapter first, then other IPv4, then IPv6, internal and
  NAT switch addresses last (`addresses`, `prefixes`, `addressNames`, `addressKinds` and `defaultAddresses` all in that order).
  The dialog's own sort follows the same rule.
- **Signing out or revoking a web session ends the person's sessions within 5 seconds** (the check ran every 30 s).

## Proven

- Go integration tests with the real server relay and the real `agent/hvrelay` code (`keepalive_integration_test.go`): a
  session lives through 3 s at one hundredth of the real timings (30 pings, a nop every 100 ms) with the agent's watchdog at the
  contract ratio; guacd's reason beats the agent's close; guest targets from `console_info` facts.
- PowerShell ordering run in `pwsh` 7.4 (test skipped where `pwsh` is missing; CI has it).
- Not proven on a real computer: the idle screen against the real guacd and VMMS. HV1 rerun must show: a console and a guest
  session stay up for more than 2 minutes, an idle one too; `hvtest-user` ends `host_auth_failed`; the second open shows
  `takesOver`; a disabled guest adapter answers `address_unknown` within about 12 s; opens to 172.16.0.85 and 10.77.0.1 give
  422/409 from the server (after the dialog's `console_info`); logout ends the session within 5 s.
