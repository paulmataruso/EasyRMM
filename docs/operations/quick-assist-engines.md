# Quick Assist: choosing the remote engine

A Quick Assist session can use one of two engines (ADR-0095). Both give the
technician the user's screen, mouse and keyboard in the console.

| | MeshAgent | Direct |
|---|---|---|
| What it is | Our MeshAgent, downloaded and started by the program the user ran | Built into that program: it captures the screen and sends it to the server |
| Start after the accept | Seconds to tens of seconds | Well under a second on the test computer |
| Needs | MeshCentral (remote access) | Nothing more: it uses the server's own web address |
| Systems | Windows and Linux | Windows, and Linux with the X11 display system. Not Wayland (see below) |
| Status | The proven default | Newer |

Neither engine can see or control Windows security prompts (such as "run as
administrator") or the lock screen. The user clicks those. The screen says so
while one is showing, and the user is told in the consent window.

## Who chooses

The narrowest choice wins:

1. **The link.** When you make a link, the *Remote engine* box next to *New link*
   picks the engine for sessions from that link. *Use the default* leaves it to
   the next level.
2. **The organization.** Quick Assist, *Links* tab, *Remote engine for this
   organization*. Organization administrators change it
   (`quickassist.engine.select`).
3. **The platform.** Settings, General, *Quick Assist remote engine*: one default
   for Windows computers and one for Linux. Super administrators change it. Both
   ship as MeshAgent.

If the chosen engine cannot serve a computer (Direct on Linux, or Direct cannot
start on that Windows computer), the session uses MeshAgent and its row says why
("Engine: MeshAgent. direct could not start ... MeshAgent is used instead").
Nothing falls back silently. Every change of a default is in the audit log
(`quickassist.engine.select`), and a fallback too
(`quickassist.session.engine_fallback`).

## Using Direct

When you accept a Direct session, its screen opens at once in the console. Click
the picture to control the computer: the mouse and the keyboard go to it. The
pointer's shape follows the computer's (text cursor, hand, arrows). *Quality*
trades speed for sharpness. *Size* fits the picture to the window or shows it at
full size. When the computer has several screens, *Screen* picks the one you see
(only that screen is sent); each screen's scaling is shown, such as "150% scaling".
*View screen* on the Active list opens it again after you close it. A second
technician who takes the session over gets the screen; the first one's screen
closes.

**Clipboard.** *Copy from the computer* puts the text on the user's clipboard on
yours; *Paste to the computer* puts the text on your clipboard on theirs. Nothing
is copied on its own. Up to 256 KB of text.

**Files.** *Send a file* sends files from your computer to the user's *Downloads*
folder (in "EasyRMM Quick Assist"), up to 100 MB a file, 50 files and 500 MB a
session. The page says for each file whether the computer saved it. There is no
way to take files from the user's computer. Files the user received stay after the
session ends.

**Try MeshAgent.** If Direct does not work well on a computer, *Try MeshAgent*
ends Direct and continues the same session with MeshAgent. The session row says
the engine changed and why.

**What the user sees and holds.** While you are attached, the user's screen has a
red frame and, at the top, a bar that says who is controlling the computer. The bar
has three switches only the user can use: *Pause* (also Ctrl+Alt+P), *Clipboard*
and *Files*. Pause stops everything (no picture, no input) until the user resumes;
the console says "The user paused the session". Your clicks on the bar do nothing.
When the user switches the clipboard or files off, those buttons go grey and say why.
Direct does not start when the frame cannot be shown; the session then uses MeshAgent.

Only the technician who holds the session can view it. Nothing is sent before the
user's Allow and your accept, and nothing after the session ends. The server
relays the pictures and never stores them. The picture is limited to a rate the
server sets, and keys and clicks too. The audit log has the start and end of every
view (with the number of files, bytes and clipboard messages) and each file sent
(`quickassist.file.upload`: name, size, and whether it was saved).

## Linux

Direct works on Linux with X11 (the display system most desktops used until
recently): screen, mouse, keyboard, clipboard, pointer shape, and the same frame and
bar for the user (Ctrl+Alt+P pauses). It does **not** work on Wayland. Wayland lets a
program see the screen and send input only through a permission portal that asks the
user, and that is different in each desktop; that route is not built. On a Wayland
computer the session uses MeshAgent and its row says "this desktop uses Wayland".

## Servers with more than one process

The picture and the keys travel through the server process that holds both
connections. EasyRMM runs as one process, so nothing is needed. If you run several
behind one address, route both connections of a session to the same one (by the
session), or the viewer connects but shows no picture.

## Seeing how fast it is

*Details* on a session lists the time of each step, and the session row shows the
engine and the time from the accept to the first picture.
