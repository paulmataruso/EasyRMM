# ADR-0093: Visual automation engine

* Status: Accepted (2026-11-28). Implemented: workflows, the engine, the
  API, the console builder, alert, schedule and device triggers, and delays
  that survive a restart (amended 2026-12-03, see Execution and Consequences).
* Asked for by the owner as feature 3 of the MSP batch (2026-11-21): a
  workflow builder that lets an MSP chain operations on events, with a
  drag-and-drop builder in the console.
* Related, unchanged: [ADR-0019](0019-monitoring-and-alerts.md) raises the
  alerts the engine hears; [ADR-0017](0017-scripts-and-jobs.md) runs the
  scripts its actions start; [ADR-0053](0053-one-notification-sender.md) limits
  the mail its notifications send.

## Context

MSPs repeat the same chains by hand: an alert opens, a technician checks
the platform, tags the machine, runs a script, mails a colleague. Alert
policies detect a condition and scripts act on a device, but nothing joins
the two. The console needs a place to build that join without code, and the
server needs to run it safely: inside one organization, with the caller's
permissions understood, and with every run on record.

## Decision

### Workflows are JSON graphs

A workflow belongs to one organization and has a name, a description, an
enabled flag and the person who created it. Its body is a graph stored as
`jsonb`:

```json
{ "nodes": [ { "id": "t", "type": "trigger", "config": {"kind": "alert"},
               "position": {"x": 40, "y": 60} } ],
  "edges": [ { "source": "t", "target": "c", "label": "" } ] }
```

`position` is the editor's and means nothing to the engine. A node's
`config` carries the settings of its type; its `kind` picks the trigger,
condition or action.

### Node types

* **Trigger**, exactly one per workflow, with nothing leading into it:
  `alert` (optionally narrowed to one alert kind), `device_online`,
  `device_offline`, `device_added`, `device_removed`, `schedule` (a
  five-field cron expression, evaluated in UTC) and `manual`.
* **Condition**, an if/else: its edges are labelled `true` and `false`, and
  the walk follows the edges labelled with its answer. Kinds: `platform`,
  `group`, `tag`, `alert_kind` and `expression`, a list of
  `field == value` or `field != value` terms joined with `&&` over
  `platform`, `groupId`, `tag`, `alertKind` and `severity`. There is no
  scripting: an expression cannot call or compute anything.
* **Action**: `run_script` (a library script, started as an ordinary job on
  the event's device), `send_email` (through the mail server in force, to
  fixed addresses, with `{{deviceName}}`, `{{alertName}}`, `{{alertKind}}`,
  `{{severity}}` and `{{workflowName}}` filled in), `suppress_alert`
  (acknowledges the alert that started the workflow), `add_tag`,
  `remove_tag` and `move_group` (to a group of the device's own site).
* **Delay**: waits 1 to 60 minutes, and a workflow's delays together may
  not exceed 120.

There is no "create ticket" action. It was asked for with the actions, but
EasyRMM has no ticket system and no PSA connector to send one to, so the
action is not offered anywhere (console, API or engine). Mail to a ticket
desk's inbox, which most PSAs turn into a ticket, is `send_email`. A real
ticket action can be added when a PSA connector exists.

### Validation

A graph is valid when it has one trigger of a known kind (a schedule
trigger with a valid cron expression), unique node ids, every node of a
known type with the settings its kind needs (a script, recipients and a
one-line subject, a tag, a group, a delay in range), edges that join
existing nodes, no edge into the trigger or from a node to itself,
`true`/`false` labels on a condition's edges, every non-trigger node
reachable, no cycle, at most 100 nodes and 300 edges. The server checks
this on every save of an enabled workflow and when one is run by hand. A
disabled workflow only has to be within the limits, so the console can save
work in progress; turning a workflow on is what demands a valid graph.

### Execution

The engine runs on the server and is event driven. Services call
`Engine.Emit(event)`, which never blocks them; the engine loads the enabled
workflows of the event's organization, keeps those whose trigger matches,
and runs each one, one after another.

A run is a synchronous walk of the graph from the trigger, one node at a
time, a node at most once. A condition follows the edges for its answer;
any other node follows all its edges. A failing node ends the run: it is
recorded as failed, the nodes not reached as skipped, and the execution as
failed with the node's message. There is no retry and no parallelism; an
automation that must be sure of a result checks for it in a later run.

A delay does not hold a goroutine or a timer. The run is parked: its
execution becomes `waiting`, with the time to resume and the nodes still to
visit (`resume_at`, `resume_queue`, `resume_seq`), and the delay's step is
`waiting`. When the server starts, and then every minute, it resumes the
runs whose time has passed: one `UPDATE ... FOR UPDATE SKIP LOCKED` takes
them and marks them `running`, so when several servers start together each
run continues on exactly one. The resumed run rebuilds its event from the
stored record, finishes the delay's step and walks on from the saved nodes
(nodes that already have a step are not visited again). A delay therefore
ends up to a minute late, and a restart loses nothing. If the workflow was
turned off or deleted while the run waited, the run ends as failed with
that reason. Delays are still bounded (above) so that an execution still
`running` three hours after it began is known to belong to a server that
stopped, and the sweep that runs at start and every hour fails it with
"interrupted"; waiting runs are not swept.

The events:

* `AlertEvent`: the monitoring service tells the engine of each alert an
  evaluation opens, after the evaluation commits.
* `ScheduleEvent`: once a minute the engine fires every enabled workflow
  whose cron expression names that minute. A unique index on the workflow
  and the scheduled minute lets one server's execution win when several
  servers fire together.
* `DeviceEvent`, for the four device kinds, each emitted once:
  `device_added` when an agent enrolls (by site token) or an enrollment
  request is approved; `device_removed` once a device was deleted by a
  person or its agent's confirmed uninstall; `device_offline` by the engine
  itself, each minute, for a device whose online time passed (three missed
  check-ins) and was not announced for that time; `device_online` on the
  first heartbeat after a device was announced offline. The announcement is
  one `UPDATE` setting `devices.offline_announced_until` to the online time
  it announced, so several servers announce a device once, a device that
  was never announced offline never produces an online event, and devices
  already quiet when this shipped are not announced. For five minutes after
  the engine starts it announces nothing, because devices only look quiet
  while the server was not listening. Quick Assist devices and devices
  whose agent was uninstalled are not announced. Devices EasyRMM knows only
  from MeshCentral raise no added or removed event.
* `ManualEvent`: a person runs a workflow from the console, optionally
  against one device.

Every event implements `Kind()` and `DeviceID()`, and also says its
organization and its facts. A workflow with a schedule or manual event is
the one that event names. Actions that need a device (a script, a tag, a
group) fail on a run that has none.

### Recording and audit

Each execution is a row in `automation_executions` holding the triggering
event; each node that ran is a row in `automation_execution_steps` with its
input, output, error and times, in order. Nodes never reached are recorded
as skipped. Every execution also writes an `automation.execute` audit
record, as the system actor `automation`, with its outcome; creating,
changing, enabling, disabling and deleting a workflow write audit records
as the person; so do the tag and group changes an action makes.

### Permissions and tenancy

`automation.view` reads workflows and what they ran; Read-Only,
Technician, Site Administrator and Organization Administrator hold it.
`automation.manage` builds, changes, enables, deletes and runs them;
Organization Administrators and Super Administrators hold it. Both are
checked at the workflow's organization. Row-level security on all three
tables limits rows to the caller's organizations; steps are visible when
their execution is.

Actions run as the system, not as the person who built the workflow, so
building a workflow is the act of granting what it does: `automation.manage`
is organization-wide for that reason, and the engine refuses any device
outside the workflow's own organization.

### Tags

The engine's conditions and actions need device tags, which did not exist.
A `device_tags` table (device, organization, tag) is added with the same
row-level security. Nothing else reads or edits tags yet.

## Consequences

* A workflow can be as powerful as its builder is trusted: a technician
  cannot build one, an organization administrator can start scripts on any
  device of the organization through it. Each run is in the audit log, and
  each script it starts is an ordinary job.
* A `device_removed` run has no device left: its actions that need one fail
  on that run. The console says so under the trigger.
* An offline event is as late as the device's online window (three
  check-ins) plus up to a minute, and a server restart delays it by five
  minutes.
* `GET /api/v1/automations/executions/{id}`, as first drafted, conflicts
  with `GET /api/v1/automations/{id}/executions` in Go's router, so an
  execution is read at `GET /api/v1/automation-executions/{id}`.
