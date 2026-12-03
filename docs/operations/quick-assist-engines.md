# Quick Assist: choosing the remote engine

A Quick Assist session can use one of two engines (ADR-0095). Both give the
technician the user's screen, mouse and keyboard in the console.

| | MeshAgent | Direct |
|---|---|---|
| What it is | Our MeshAgent, downloaded and started by the program the user ran | Built into that program: it captures the screen and sends it to the server |
| Start after the accept | Seconds to tens of seconds | Well under a second on the test computer |
| Needs | MeshCentral (remote access) | Nothing more: it uses the server's own web address |
| Systems | Windows and Linux | Windows only for now |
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
the picture to control the computer: the mouse and the keyboard go to it. *Quality*
trades speed for sharpness. *View screen* on the Active list opens it again after
you close it. A second technician who takes the session over gets the screen; the
first one's screen closes.

Only the technician who holds the session can view it. Nothing is sent before the
user's Allow and your accept, and nothing after the session ends. The server
relays the pictures and never stores them. The picture is limited to a rate the
server sets, and keys and clicks too.

## Seeing how fast it is

*Details* on a session lists the time of each step, and the session row shows the
engine and the time from the accept to the first picture.
