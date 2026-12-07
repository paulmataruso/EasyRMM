# fix/wizard-rc27

Three bugs from the rc.27 real-machine proof of the firewall wizard.

## Changelog

- **The Linux wizard no longer misses an SSH port (safety).**
  - Cause: the ports route answered from the list the computer last reported, however old. On the proof computer that list held only
    port 22 after sshd was set to listen on 2222 too, so the policy was built without 2222 and the preview said 2222 would be blocked.
  - Fix, on the computer: the ports also come from `Port` and `ListenAddress` lines in `sshd_config` and `sshd_config.d`, next to the
    listening sockets, `sshd -T` and `ssh.socket`. Fix, in the policy: the server sends the ports it built the policy on (`p-sshport`);
    a preview or apply refuses (`ssh_ports_changed`) if sshd listens on another port, and the preview reports the real ports, which the
    server keeps, so the next preview is built on them.
  - Windows: Remote Desktop and OpenSSH ports also come from the listening ports of their services (a service that has its own
    process), not only from the registry and `sshd_config`.
- **A change settles when the agent comes back.** The server reads the host's record by timer (two minutes past the deadline, then every
  five minutes). An agent that was away at the deadline now has its overdue change read at its first heartbeat after the gap
  (`changes.AgentReturned`), at most once in five minutes. The 20 minute `unknown` fallback stays.
  - I could not find a defect in the status read itself by reading the code; the real cause of the 30 minutes was not reproduced.
- **Editing the description of a built-in Windows rule is refused before anything changes.** Its description is a resource string
  (`@FirewallAPI.dll,-28776`). The proof showed Windows did not keep a new text. Microsoft's Set-NetFirewallRule page does not say
  either way. The scripts refuse with "Windows supplies this rule's description; it can't be changed."

## Proven

- Tests with fixtures of real `ss -Hltnp` output: two ports, socket activation, IPv6; configuration files; refusal in preview and apply.
- Go integration test (real database): agent down across the deadline, then back; one early read; the record settles.
- Not proven on a real computer: all three (no machine used).
