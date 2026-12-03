# feat-quickassist-fast notes

Changelog: Changed: when a Quick Assist session ends, it leaves the Active list at once and shows in Ended while the computer cleans up; the console is told by a WebSocket push instead of waiting for its 3-second request. Added: each session's Details show the time of every step of its start, to measure the wait from Allow to a usable session. Changed: the runner asks every second, not every 20, while it waits for the technician, and looks for MeshAgent's id every 250 ms.

Implementation status: ADR-0080 amended (2026-12-03); slices A and the instrumentation of B built. Not built: the other tunings and the second engine (B and C of the plan).

Migration: `90001_quick_assist_step_times.sql` (needs renumbering at integration).

Proven: Go integration tests against PostgreSQL (two-message end, key kept until the report, stream events per organization, step times); web unit tests (Details, stream hook). Not proven on a real computer: see the report.

Privacy: none; step times are timestamps of the session.
