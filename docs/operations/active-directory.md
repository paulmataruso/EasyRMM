# Active Directory

## SYSVOL replication

SYSVOL holds the Group Policy files and sign-in scripts. If Group Policy
applies on some computers and not others, look here first: open a domain
controller, **Roles**, **Active Directory**, *SYSVOL replication*.

| What you see | What to do |
|---|---|
| The old File Replication Service is still in use | Finish the move to DFS Replication with `dfsrmig` before adding a newer controller |
| SYSVOL or NETLOGON not shared | Read that controller's last event; open the view on it |
| Paused on this controller (event 2213) | Back up SYSVOL, then **Resume replication** |
| Event 4012 | The controller was away too long; it needs a non-authoritative synchronization |
| Events 5002, 5008, 5014 | The controllers cannot talk to each other; check the network and the other controller |

A controller usually may not read another one's replication state, events or
backlog: open the view on each controller. Shares are seen from either side.
Forcing a rebuild of SYSVOL is not done from the console; follow
[Microsoft's article](https://learn.microsoft.com/en-us/troubleshoot/windows-server/group-policy/force-authoritative-non-authoritative-synchronization).
The design is [ADR-0136](../architecture/adr/0136-sysvol-replication-health.md).
