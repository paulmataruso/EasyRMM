# fix/wallpaper-sessions: the session wallpaper in RDP sessions

**Cause.** `Platform.Console()` returned only the console user's session, so a brokered RDP session was never drawn, and nothing
counted such a session as a remote session. A second defect, seen on .74: `Capture` used `ReadValueNames(128)`, which returns
`io.EOF` for a key with no values, so the first draw for a user with an empty `Explorer\Wallpapers` key failed with `EOF`.

**Design (owner's item 6: draw only what a technician views, never interfere with other users).**
`Platform.Sessions()` lists signed-in sessions with `IsConsole` and `Loopback` (`WTSClientAddress` is 127.0.0.1). The policy has
`sessions` (MeshAgent/Direct desktop: the console) and `rdpSessions` (brokered RDP, counted by the relay service: device-RDP
sessions with their agent attached; the agents service nudges the agent on a change). A session is viewed when
`sessions > 0 && console` or `rdpSessions > 0 && loopback`. Entries are per (user, session); a second session of a user reuses the
saved settings.

**Why loopback is reliable.** The agent's device RDP relay dials 127.0.0.1:3389 itself (ADR-0107), so the only RDP session whose
client is loopback is one it brokered. Not guessed: IPv4 127.x only; anything else is not drawn. Residual: a user who opens their
own RDP to 127.0.0.1 while a brokered session is attached is drawn on too.

**Proof on .74.** RDP was off; turned on for the test (`fDenyTSConnections`, TermService, the UserMode TCP rule, testuser in Remote
Desktop Users). The server's relay could not be used (the host runs rc.39 without this change), so the policy was driven in
process by a throwaway harness running the real manager and platform as SYSTEM, and the relay was mimicked: the harness dialed out
to a bridge on the dev host, and on the first client bytes dialed 127.0.0.1:3389 and piped, as the agent does. FreeRDP in a
throwaway container signed in as testuser through the bridge: `WTSClientAddress` read loopback, console-only policy left it
alone, the rdp policy drew the BMP, policy off restored the user's picture (profile never changed). A direct RDP session
(rmmadmin from the dev host) read loopback=false and was untouched under every policy. Windows 11 allows one interactive user at
a time, so the two-users-at-once case is a unit test, not a machine test.
Restored: `fDenyTSConnections=1`, TermService Stopped (Manual), the rule Disabled, group membership removed, sessions logged off,
task, staging folder and containers removed. The leftover task `EasyRMM-p16-signin` on .74 is not mine.
