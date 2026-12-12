# fix/wallpaper-sessions: the session wallpaper in RDP sessions

**Cause.** `Platform.Console()` returned only `WTSGetActiveConsoleSessionId`'s user, and the manager restored every entry whose
user was not that one. On a server with nobody at the console and technicians in RDP sessions, nothing was ever drawn.
A second defect showed up on .74: `Capture` used `ReadValueNames(128)`, which returns `io.EOF` for a key with no values, so the
first draw for a user with an empty `Explorer\Wallpapers` key failed with `EOF` (seen in the proof run before the fix).

**Change.** `Platform.Sessions()` (WTSEnumerateSessions, active or disconnected, with a user token); entries are per
(SID, session); a second session of a user reuses the saved settings of the first; pictures and backups are per session; a
session that ends is restored (in another session of the same user if there is one); `io.EOF` is no longer an error.

**Proof on .74 (EASYRMM-W11).** RDP was off and was turned on for the test only, `EASYRMMTEST\testuser` added to Remote Desktop Users
for it, signed in over RDP from FreeRDP in a throwaway container (console session 1 empty). The real manager and platform ran as
SYSTEM from a staging folder with a device-only policy (in process; no server involved): before, the session's
`SPI_GETDESKWALLPAPER` named the user's picture; with the policy on it named the agent's BMP; after the policy went off it named the
user's picture again, the user's `Control Panel\Desktop` values never changed, and the state and pictures were gone.
Restored: `fDenyTSConnections=1`, TermService Stopped (Manual), the UserMode TCP rule Disabled, group membership removed,
testuser logged off, staging folder removed. Nothing left behind.

**Not proven.** The server's signal is still the gateway's desktop-relay count, so an RDP-only technician does not switch it on by
itself; the proof drove the policy directly.
