# ADR-0093: Visual automation engine

* Status: Accepted (2026-11-28). Implemented: workflows, the engine, the
  API, the console builder, alert and schedule triggers. Not implemented:
  device online, offline, added and removed events, which no service emits
  yet (see Consequences).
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

Ticket creation, asked for with the actions, waits: EasyRMM has no ticket
system to call.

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

A delay holds the run's goroutine on a timer. Delays are bounded (above) so
that an execution still `running` three hours after it began is known to
belong to a server that stopped, and the sweep that runs at start and every
hour fails it with "interrupted". Runs do not resume after a restart.

The events:

* `AlertEvent`: the monitoring service tells the engine of each alert an
  evaluation opens, after the evaluation commits.
* `ScheduleEvent`: once a minute the engine fires every enabled workflow
  whose cron expression names that minute. A unique index on the workflow
  and the scheduled minute lets one server's execution win when several
  servers fire together.
* `DeviceEvent` for the four device kinds: the type exists and the trigger
  matches it; no emitter is wired yet.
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
* Device online/offline/added/removed triggers are accepted and saved but
  never fire until the services that know of those changes call `Emit`. The
  console says so.
* A restart abandons runs that were waiting in a delay. This is deliberate:
  durable timers would need a resume protocol, and one hour of delay is
  enough for the cases asked for.
* `GET /api/v1/automations/executions/{id}`, as first drafted, conflicts
  with `GET /api/v1/automations/{id}/executions` in Go's router, so an
  execution is read at `GET /api/v1/automation-executions/{id}`.
