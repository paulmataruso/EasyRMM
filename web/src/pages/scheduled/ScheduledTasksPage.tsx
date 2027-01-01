import { useMemo, useState, type FormEvent } from "react";
import { Link } from "react-router";
import { CalendarClock, Eye, FileText, Pause, Pencil, Play, Plus, History, ShieldCheck, Trash2, XCircle } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useList, useOrganizations, useSites } from "../../api/hooks";
import type {
  Device,
  DeviceGroup,
  MaintenanceWindow,
  MissedRunRule,
  ScheduleKind,
  ScheduledRunState,
  ScheduledTask,
  ScheduledTaskInput,
  TaskStep,
  TaskStepKind,
  ScheduledTaskRun,
  ScheduledTaskState,
  Script,
  TaskSchedule,
} from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { ScopeNote, UNKNOWN_SCOPE, useNodeScope } from "../../components/ScopeNote";
import { selectionOf, TypedCount, useTargetPreview, type JobTarget } from "../../components/JobTargets";
import { PackageIdPicker } from "../../components/PackageIdPicker";
import { useToast } from "../../components/Toast";
import {
  Alert,
  Badge,
  Button,
  EmptyState,
  ErrorState,
  Field,
  IconButton,
  InlineError,
  PageHeader,
  Select,
  Spinner,
  TableWrap,
  Tabs,
  TextField,
  Toolbar,
  type Tone,
} from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { ScriptPicker } from "../scripts/ScriptPicker";
import { PreviewDialog } from "./ApproveTask";
import { RunReportDialog, OUTCOME_TONE } from "./RunReport";
import { ScheduleCalendar } from "./ScheduleCalendar";
import { scriptUsableAt } from "../scripts/scriptText";

const DAY_NAMES = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];

const STATE_TONE: Record<ScheduledTaskState, Tone> = { active: "ok", paused: "warn", canceled: "neutral", completed: "neutral" };

/** Why a task whose script is gone does not run, and what to do (the server's run record says the same: schedule.MissingScript). */
const SCRIPT_MISSING =
  "The script this task ran no longer exists: it was deleted, or it was a built-in script that this version of EasyRMM no longer has. Its runs fail until you choose another script and save the task.";
const RUN_TONE: Record<ScheduledRunState, Tone> = { pending: "info", running: "info", succeeded: "ok", failed: "danger", skipped: "neutral" };

/** One line saying when a task runs, in the zone of its site or organization. */
export function describeSchedule(s: TaskSchedule, timezone: string): string {
  const at = s.at ?? "";
  switch (s.kind) {
    case "once":
      return `Once, ${s.date} ${at} (${timezone})`;
    case "daily":
      return `Every day at ${at} (${timezone})`;
    case "weekly":
      return `${(s.days ?? []).map((d) => DAY_NAMES[d]).join(", ")} at ${at} (${timezone})`;
    case "monthly":
      return `Day ${s.dayOfMonth} of each month at ${at} (${timezone})`;
    case "interval": {
      const m = s.everyMinutes ?? 0;
      return m % 1440 === 0 ? `Every ${m / 1440} day(s)` : m % 60 === 0 ? `Every ${m / 60} hour(s)` : `Every ${m} minutes`;
    }
  }
}

export function useCanSchedule(): boolean {
  const { can, session } = useAuth();
  return session?.isSuperAdmin === true || can("script.run");
}

export function ScheduledTasksPage() {
  const url = useUrlState();
  const toast = useToast();
  const canSchedule = useCanSchedule();
  const state = url.get("state");
  const view = url.get("view") === "calendar" ? "calendar" : "list";
  const [preview, setPreview] = useState<{ task: ScheduledTask; approve: boolean } | null>(null);
  const scope = useNodeScope();
  const ready = scope.status === "ok";
  // Tasks are kept by organization and site, so a group or a computer lists its site's (ADR-0143 M5).
  const narrow = scope.level === "group" || scope.level === "device";
  const list = useList<ScheduledTask>(
    ready ? "/scheduled-tasks" : null,
    { state: state || undefined, organizationId: scope.organizationId || undefined, siteId: scope.siteId || undefined },
    { keepPrevious: true },
  );
  // The computers of a chosen group, to find the tasks that name one of them.
  const members = useList<Device>(ready && scope.level === "group" ? "/devices" : null, { groupId: scope.groupId }, { staleTime: 30_000 });
  const memberIds = useMemo(() => new Set(members.items.map((d) => d.id)), [members.items]);
  const targetsChosen = (t: ScheduledTask) => {
    if (!narrow) return false;
    if (scope.groupId && t.targets.selection?.kind === "group" && t.targets.selection.id === scope.groupId) return true;
    return t.targets.deviceIds.some((id) => (scope.level === "device" ? id === scope.deviceId : memberIds.has(id)));
  };
  // Those that name the chosen group or computer come first; the rest keep the server's order.
  const rows = [...list.items].sort((a, b) => Number(targetsChosen(b)) - Number(targetsChosen(a)));
  const chosenName = scope.level === "device" ? scope.deviceName : `the group ${scope.groupName}`;
  const [editing, setEditing] = useState<ScheduledTask | "new" | null>(null);
  const [cancelling, setCancelling] = useState<ScheduledTask | null>(null);
  const [history, setHistory] = useState<ScheduledTask | null>(null);
  const [deleting, setDeleting] = useState<ScheduledTask | null>(null);
  const remove = useApiMutation((id: string) => api.del(`/scheduled-tasks/${id}`), {
    invalidate: ["/scheduled-tasks"],
    onSuccess: () => {
      toast.success(`Deleted ${deleting?.name ?? "the task"}.`);
      setDeleting(null);
    },
  });

  const act = useApiMutation((v: { id: string; action: "pause" | "resume" | "cancel" }) => api.post<ScheduledTask>(`/scheduled-tasks/${v.id}/${v.action}`), {
    invalidate: ["/scheduled-tasks"],
    onSuccess: (t, v) => {
      toast.success(`${v.action === "pause" ? "Paused" : v.action === "resume" ? "Resumed" : "Cancelled"} ${t.name}.`);
      setCancelling(null);
    },
  });

  const newButton = (
    <Button variant="primary" onClick={() => setEditing("new")}>
      <Plus className="size-4" aria-hidden />
      New scheduled task
    </Button>
  );

  return (
    <>
      <PageHeader
        title="Scheduled tasks"
        subtitle="Run a library script on a schedule, in the time zone of the site or organization. The script is pinned by its SHA-256: if it changes, runs stop until you review and save the task again. A built-in script that an upgrade of EasyRMM changes keeps running."
        actions={canSchedule ? newButton : undefined}
      />
      {ready && scope.level !== "all" && (
        <ScopeNote>
          {scope.level === "organization" && `Tasks of ${scope.organizationName}.`}
          {scope.level === "site" &&
            `Tasks set up for the site ${scope.siteName}. Tasks set up for the whole organization can also run here: choose ${scope.organizationName} to see them.`}
          {narrow &&
            `Tasks are kept by site: these are the ones of ${scope.siteName}${view === "list" ? `, those that name ${chosenName} first` : ""}. Tasks set up for the whole organization can also run here.`}
        </ScopeNote>
      )}
      <Tabs
        tabs={[
          { id: "list", label: "Tasks" },
          { id: "calendar", label: "Calendar" },
        ]}
        active={view}
        onChange={(id) => url.go({ view: id === "calendar" ? "calendar" : "" })}
      />
      {scope.status === "unknown" ? (
        <Alert tone="warn">{UNKNOWN_SCOPE}</Alert>
      ) : scope.status === "loading" ? (
        <Spinner />
      ) : view === "calendar" ? (
        <ScheduleCalendar />
      ) : (
        <>
      <Toolbar>
        <Select aria-label="State" value={state} onChange={(e) => url.set({ state: e.target.value })} className="max-w-[12rem]">
          <option value="">Every state</option>
          <option value="active">Active</option>
          <option value="paused">Paused</option>
          <option value="completed">Completed</option>
          <option value="canceled">Cancelled</option>
        </Select>
      </Toolbar>

      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState title={scope.level === "all" ? "No scheduled tasks" : "No scheduled tasks here"} icon={<CalendarClock className="size-8" aria-hidden />} action={canSchedule && !state ? newButton : undefined}>
          Schedule a script once, daily, weekly, monthly or on an interval.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Name</th>
                <th className="hidden md:table-cell">Where</th>
                <th>Schedule</th>
                <th>Next run</th>
                <th>State</th>
                <th className="w-0">
                  <span className="sr-only">Actions</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {rows.map((t) => (
                <tr key={t.id}>
                  <td>
                    <div className="font-medium text-fg">
                      {t.name}
                      {targetsChosen(t) && (
                        <Badge tone="info" className="ml-2">
                          Names {scope.level === "device" ? "this computer" : "this group"}
                        </Badge>
                      )}
                    </div>
                    <div className="text-xs text-muted">
                      {t.stepKind === "script" && t.scriptId && !t.scriptMissing ? (
                        <Link to={`/scripts/${t.scriptId}`} className="hover:text-fg">
                          {t.scriptName || "Script removed"}
                        </Link>
                      ) : (
                        describeStep(t)
                      )}{" "}
                      · owner {t.ownerEmail || "unknown"}
                    </div>
                    {t.scriptChanged && t.state !== "canceled" && (
                      <Badge tone="danger" className="mt-1" title="The library script no longer matches the pinned SHA-256; runs fail until the task is saved again.">
                        Script changed
                      </Badge>
                    )}
                    {t.needsApproval && !t.approved && t.state !== "canceled" && t.state !== "completed" && (
                      <Badge tone="warn" className="mt-1" title="A restart, shutdown, service stop or uninstall waits for a second person to approve it. Until then each run is skipped.">
                        Waiting for approval
                      </Badge>
                    )}
                    {t.scriptMissing && t.state !== "canceled" && t.state !== "completed" && (
                      <Badge tone="danger" className="mt-1" title={SCRIPT_MISSING}>
                        Script no longer exists
                      </Badge>
                    )}
                  </td>
                  <td className="hidden md:table-cell">{t.siteName ? `${t.organizationName} / ${t.siteName}` : t.organizationName}</td>
                  <td className="text-sm">{describeSchedule(t.schedule, t.timezone)}</td>
                  <td title={formatDateTime(t.nextRunAt)}>{t.nextRunAt ? formatRelative(t.nextRunAt) : "—"}</td>
                  <td>
                    <Badge tone={STATE_TONE[t.state]}>{t.state}</Badge>
                  </td>
                  <td>
                    <div className="flex gap-1">
                      <IconButton label={`History of ${t.name}`} onClick={() => setHistory(t)}>
                        <History className="size-4" aria-hidden />
                      </IconButton>
                      <IconButton label={`Dry run of ${t.name}`} onClick={() => setPreview({ task: t, approve: false })}>
                        <Eye className="size-4" aria-hidden />
                      </IconButton>
                      {t.canEdit && t.needsApproval && !t.approved && (t.state === "active" || t.state === "paused") && (
                        <IconButton label={`Approve ${t.name}`} onClick={() => setPreview({ task: t, approve: true })}>
                          <ShieldCheck className="size-4" aria-hidden />
                        </IconButton>
                      )}
                      {t.canEdit && t.state === "active" && (
                        <IconButton label={`Pause ${t.name}`} onClick={() => act.mutate({ id: t.id, action: "pause" })}>
                          <Pause className="size-4" aria-hidden />
                        </IconButton>
                      )}
                      {t.canEdit && t.state === "paused" && (
                        <IconButton label={`Resume ${t.name}`} onClick={() => act.mutate({ id: t.id, action: "resume" })}>
                          <Play className="size-4" aria-hidden />
                        </IconButton>
                      )}
                      {t.canEdit && (t.state === "canceled" || t.state === "completed") && (
                        <IconButton label={`Delete ${t.name}`} onClick={() => setDeleting(t)}>
                          <Trash2 className="size-4" aria-hidden />
                        </IconButton>
                      )}
                      {t.canEdit && (t.state === "active" || t.state === "paused") && (
                        <>
                          <IconButton label={`Edit ${t.name}`} onClick={() => setEditing(t)}>
                            <Pencil className="size-4" aria-hidden />
                          </IconButton>
                          <IconButton label={`Cancel ${t.name}`} onClick={() => setCancelling(t)}>
                            <XCircle className="size-4" aria-hidden />
                          </IconButton>
                        </>
                      )}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {act.isError && <InlineError error={act.error} />}
        </>
      )}

      {preview && <PreviewDialog task={preview.task} approve={preview.approve} onClose={() => setPreview(null)} />}
      {editing && (
        <TaskDialog
          task={editing === "new" ? null : editing}
          defaultOrganizationId={scope.organizationId}
          defaultSiteId={scope.siteId}
          onClose={() => setEditing(null)}
        />
      )}
      {history && <HistoryDialog task={history} onClose={() => setHistory(null)} />}
      <ConfirmDialog
        open={cancelling !== null}
        onClose={() => setCancelling(null)}
        onConfirm={() => cancelling && act.mutate({ id: cancelling.id, action: "cancel" })}
        title="Cancel this task?"
        confirmLabel="Cancel task"
        tone="danger"
        loading={act.isPending}
        error={act.error}
      >
        {cancelling?.name} will not run again. Its history stays. Cancelling cannot be undone; pause the task to keep it.
      </ConfirmDialog>
      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting.id)}
        title="Delete this task?"
        confirmLabel="Delete task"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        {deleting?.name} leaves the list, and its failure alerts close. Its runs and the audit log keep their record.
      </ConfirmDialog>
    </>
  );
}

function HistoryDialog({ task, onClose }: { task: ScheduledTask; onClose: () => void }) {
  const runs = useList<ScheduledTaskRun>(`/scheduled-tasks/${task.id}/runs`);
  const [report, setReport] = useState<ScheduledTaskRun | null>(null);
  return (
    <Dialog open onClose={onClose} title={`History of ${task.name}`} size="lg">
      {runs.isPending ? (
        <Spinner />
      ) : runs.isError ? (
        <ErrorState error={runs.error} onRetry={() => void runs.refetch()} compact />
      ) : runs.items.length === 0 ? (
        <p className="text-sm text-muted">It has not run yet.</p>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Scheduled for</th>
                <th>Result</th>
                <th>Jobs</th>
                <th>
                  <span className="sr-only">Report</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {runs.items.map((r) => (
                <tr key={r.id}>
                  <td>{formatDateTime(r.scheduledFor)}</td>
                  <td>
                    <Badge tone={RUN_TONE[r.state]}>{r.state}</Badge>
                    {r.outcome && r.outcome !== "succeeded" && (
                      <Badge tone={OUTCOME_TONE[r.outcome] ?? "neutral"} className="ml-1" title="What the jobs came to once all had ended">
                        {r.outcome === "partial" ? `${r.failed} failed` : r.outcome}
                      </Badge>
                    )}
                    {r.retryOf && <Badge tone="info" className="ml-1">retry</Badge>}
                    {r.detail && <div className="mt-1 text-xs text-muted">{r.detail.trim()}</div>}
                  </td>
                  <td>
                    {r.jobIds.length === 0
                      ? "—"
                      : r.jobIds.map((id, i) => (
                          <Link key={id} to={`/jobs/${id}`} className="mr-2 text-accent hover:underline">
                            Job {i + 1}
                          </Link>
                        ))}
                  </td>
                  <td>
                    {(r.jobIds.length > 0 || r.state === "failed") && (
                      <IconButton label={`Report of the run scheduled for ${formatDateTime(r.scheduledFor)}`} onClick={() => setReport(r)}>
                        <FileText className="size-4" aria-hidden />
                      </IconButton>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {report && <RunReportDialog taskId={task.id} taskName={task.name} runId={report.id} canRetry={task.canEdit} onClose={() => setReport(null)} />}
    </Dialog>
  );
}

/** Says what a task's step does, for the list. */
export function describeStep(t: Pick<ScheduledTask, "stepKind" | "step" | "scriptName">): string {
  const where = t.step.platform ? ` (${t.step.platform === "windows" ? "Windows" : "Linux"} only)` : "";
  switch (t.stepKind) {
    case "restart":
      return `Restart${where}`;
    case "shutdown":
      return `Shut down${where}`;
    case "service": {
      const verb = ({ service_start: "Start", service_stop: "Stop", service_restart: "Restart" } as Record<string, string>)[t.step.action ?? "service_restart"] ?? "Restart";
      return `${verb} service ${t.step.service ?? ""}${where}`;
    }
    case "selftest":
      return `${t.step.action === "extended" ? "Extended" : "Short"} drive self-test${where}`;
    case "software": {
      const sw = t.step.software;
      const verb = { install: "Install", upgrade: "Update", uninstall: "Uninstall" }[sw?.action ?? "install"];
      return `${verb} ${sw?.package ?? ""}${sw?.version ? ` ${sw.version}` : ""}`;
    }
    default:
      return t.scriptName || "Script removed";
  }
}

const hhmm = (v: string | undefined) => v ?? "03:00";

function TaskDialog({
  task,
  defaultOrganizationId,
  defaultSiteId,
  onClose,
}: {
  task: ScheduledTask | null;
  /** The node chosen in the tree, which a new task starts with. */
  defaultOrganizationId: string;
  defaultSiteId: string;
  onClose: () => void;
}) {
  const toast = useToast();
  const orgs = useOrganizations();
  const [name, setName] = useState(task?.name ?? "");
  const [organizationId, setOrganizationId] = useState(task?.organizationId ?? defaultOrganizationId);
  const [siteId, setSiteId] = useState(task ? (task.siteId ?? "") : defaultSiteId);
  const [stepKind, setStepKind] = useState<TaskStepKind>(task?.stepKind ?? "script");
  const [scriptId, setScriptId] = useState(task?.scriptId ?? "");
  const [platform, setPlatform] = useState(task?.step.platform ?? "");
  const [svcAction, setSvcAction] = useState<"service_start" | "service_stop" | "service_restart">(
    task?.stepKind === "service" && task.step.action ? (task.step.action as "service_start" | "service_stop" | "service_restart") : "service_restart",
  );
  const [testKind, setTestKind] = useState<"short" | "extended">(task?.stepKind === "selftest" && task.step.action === "extended" ? "extended" : "short");
  const [svcName, setSvcName] = useState(task?.step.service ?? "");
  const [swAction, setSwAction] = useState(task?.step.software?.action ?? "install");
  const [swManager, setSwManager] = useState(task?.step.software?.manager ?? "system");
  const [swPackage, setSwPackage] = useState(task?.step.software?.package ?? "");
  const [swVersion, setSwVersion] = useState(task?.step.software?.version ?? "");
  const [args, setArgs] = useState((task?.scriptArgs ?? []).join("\n"));
  const [kind, setKind] = useState<ScheduleKind>(task?.schedule.kind ?? "daily");
  const [date, setDate] = useState(task?.schedule.date ?? "");
  const [at, setAt] = useState(hhmm(task?.schedule.at));
  const [days, setDays] = useState<number[]>(task?.schedule.days ?? [1]);
  const [dayOfMonth, setDayOfMonth] = useState(task?.schedule.dayOfMonth ?? 1);
  const [every, setEvery] = useState(task?.schedule.everyMinutes ?? 60);
  const [rule, setRule] = useState<MissedRunRule>(task?.missedRunRule ?? "skip");
  const [waitHours, setWaitHours] = useState(task?.waitHours ?? 24);
  const [repin, setRepin] = useState(false);
  const [windowId, setWindowId] = useState(task?.windowId ?? "");
  const [stagger, setStagger] = useState(task?.staggerMinutes ?? 0);
  const [onlyOnline, setOnlyOnline] = useState(task?.onlyIfOnline ?? false);
  // Which devices a script task runs on, found again at each run: all of them here, a device group, or a tag.
  const held = task?.targets.selection;
  const [devices, setDevices] = useState<"all" | "group" | "tag">(held?.kind === "group" || held?.kind === "tag" ? held.kind : "all");
  const [groupId, setGroupId] = useState(held?.kind === "group" ? held.id : "");
  const [tag, setTag] = useState(held?.kind === "tag" ? (held.tag ?? "") : "");
  const [typed, setTyped] = useState("");
  const windows = useApi<{ windows: MaintenanceWindow[] }>(
    organizationId ? `/organizations/${organizationId}/maintenance-windows` : null,
    { siteId: siteId || undefined, purpose: "tasks" },
  );
  const sites = useSites(organizationId || null);
  const groups = useList<DeviceGroup>(devices === "group" && siteId ? `/sites/${siteId}/device-groups` : null);
  const tagged = tag.trim();
  const picked: JobTarget | null =
    devices === "group" && groupId
      ? { kind: "group", id: groupId, label: `Group ${groups.items.find((g) => g.id === groupId)?.name ?? ""}`.trim() }
      : devices === "tag" && tagged && organizationId
        ? { kind: "tag", id: organizationId, tag: tagged, label: `Tag ${tagged}` }
        : null;
  const counts = useTargetPreview(stepKind === "script" && !!scriptId, picked ?? { kind: "devices", devices: [] }, stepKind === "script" && scriptId ? { purpose: "script", scriptId } : null);
  const selecting = stepKind === "script" && devices !== "all";
  // The scripts the server accepts for a task here: the shared ones (the built-in library among them), the
  // organization's own, and the site's own when the task is for one site.
  const library = useList<Script>(organizationId ? "/scripts" : null);
  const scripts = useMemo(() => library.items.filter((s) => scriptUsableAt(s, organizationId, siteId)), [library.items, organizationId, siteId]);

  // An uploaded package's step is made by Deploy on the Software page; here it is kept as it is.
  const privateStep = task?.stepKind === "software" && task.step.software?.manager === "private";
  const step: TaskStep | undefined = privateStep
    ? task.step
    :
    stepKind === "script"
      ? undefined
      : stepKind === "software"
        ? { software: { action: swAction, manager: swManager, package: swPackage, ...(swVersion ? { version: swVersion } : {}) } }
        : stepKind === "service"
          ? { action: svcAction, service: svcName, platform: platform as "windows" | "linux" }
          : stepKind === "selftest"
            ? { action: testKind, platform }
            : { platform };

  const save = useApiMutation(
    (schedule: TaskSchedule) => {
      const scriptArgs = args.split("\n").filter((a) => a !== "");
      if (task) {
        return api.patch<ScheduledTask>(`/scheduled-tasks/${task.id}`, {
          name,
          ...(stepKind === "script" ? { scriptId: scriptId || undefined, scriptArgs, repin } : { step }),
          ...(stepKind === "script" && selecting && picked ? { selection: selectionOf(picked), confirmCount: counts.willRun } : {}),
          ...(stepKind === "script" && !selecting && held ? { deviceIds: [] } : {}),
          schedule,
          missedRunRule: rule,
          waitHours,
          windowId: windowId || undefined,
          clearWindow: windowId === "",
          staggerMinutes: stagger,
          onlyIfOnline: onlyOnline,
        });
      }
      const input: ScheduledTaskInput = {
        name,
        organizationId,
        siteId: siteId || null,
        stepKind,
        step,
        ...(stepKind === "script" ? { scriptId, scriptArgs } : { scriptArgs: [] }),
        deviceIds: [],
        ...(stepKind === "script" && selecting && picked ? { selection: selectionOf(picked) as NonNullable<ScheduledTaskInput["selection"]>, confirmCount: counts.willRun } : {}),
        schedule,
        missedRunRule: rule,
        waitHours,
        windowId: windowId || null,
        staggerMinutes: stagger,
        onlyIfOnline: onlyOnline,
      };
      return api.post<ScheduledTask>("/scheduled-tasks", input);
    },
    {
      invalidate: ["/scheduled-tasks"],
      onSuccess: (t) => {
        toast.success(`Saved ${t.name}.`);
        onClose();
      },
    },
  );

  function submit(e: FormEvent) {
    e.preventDefault();
    if (selecting && (!picked || counts.willRun === 0 || typed.trim() !== String(counts.willRun))) return;
    const schedule: TaskSchedule = { kind };
    if (kind !== "interval") schedule.at = at;
    if (kind === "once") schedule.date = date;
    if (kind === "weekly") schedule.days = days;
    if (kind === "monthly") schedule.dayOfMonth = dayOfMonth;
    if (kind === "interval") schedule.everyMinutes = every;
    save.mutate(schedule);
  }

  return (
    <Dialog open onClose={onClose} title={task ? `Edit ${task.name}` : "New scheduled task"} size="lg">
      <form onSubmit={submit} className="flex flex-col gap-4">
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} required maxLength={200} />
        {!task && (
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label="Organization" htmlFor="st-org" required>
              <Select
                id="st-org"
                value={organizationId}
                onChange={(e) => {
                  setOrganizationId(e.target.value);
                  setSiteId("");
                  setScriptId("");
                }}
                required
              >
                <option value="">Choose…</option>
                {orgs.items.map((o) => (
                  <option key={o.id} value={o.id}>
                    {o.name}
                  </option>
                ))}
              </Select>
            </Field>
            <Field label="Site" htmlFor="st-site" hint="Leave empty for every site of the organization.">
              <Select
                id="st-site"
                value={siteId}
                onChange={(e) => {
                  setSiteId(e.target.value);
                  setScriptId("");
                }}
                disabled={!organizationId}
              >
                <option value="">Every site</option>
                {sites.items.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name}
                  </option>
                ))}
              </Select>
            </Field>
          </div>
        )}
        <Field label="Action" htmlFor="st-step" hint={task ? "The kind of action cannot change; make a new task for that." : "Restarts, shutdowns and service actions run as scripts of EasyRMM's own; each device gets one action at a time."}>
          <Select id="st-step" value={stepKind} onChange={(e) => setStepKind(e.target.value as TaskStepKind)} disabled={!!task}>
            <option value="script">Run a library script</option>
            <option value="software">Install, update or remove software</option>
            <option value="restart">Restart computers</option>
            <option value="shutdown">Shut down computers</option>
            <option value="service">Start, stop or restart a service</option>
            <option value="selftest">Test the drives (SMART self-test)</option>
          </Select>
        </Field>
        {stepKind === "script" && (
          <>
          <ScriptPicker
            id="st-script"
            scripts={scripts}
            value={scriptId}
            onChange={setScriptId}
            required
            disabled={!organizationId && !task}
            error={fieldError(save.error, "scriptId")}
            withPlatform
            current={task?.scriptId ? { id: task.scriptId, name: task.scriptName || "The script that no longer exists" } : undefined}
            hint="Pinned by its SHA-256 when you save; an upgrade of EasyRMM that changes a built-in script moves the pin with it. Devices are picked at each run: every device here the script can run on, or the group or tag chosen below."
          />
          {task?.scriptMissing && scriptId === task.scriptId && (
            <Alert tone="danger" title="The script no longer exists">
              {SCRIPT_MISSING}
            </Alert>
          )}
          {task?.scriptChanged && (
            <Alert tone="warn" title="The script has changed since it was pinned">
              <label className="flex items-center gap-2 text-sm">
                <input type="checkbox" checked={repin} onChange={(e) => setRepin(e.target.checked)} />
                I have reviewed the script and want this task to run its current version.
              </label>
            </Alert>
          )}
          <Field label="Devices" htmlFor="st-devices" hint="Found again at each run. A run that finds more devices than you confirmed here is held, never widened.">
            <Select
              id="st-devices"
              value={devices}
              onChange={(e) => {
                setDevices(e.target.value as typeof devices);
                setTyped("");
              }}
            >
              <option value="all">Every device here that can run it</option>
              <option value="group" disabled={!siteId && !task}>
                A device group (choose a site above)
              </option>
              <option value="tag">Devices with a tag</option>
            </Select>
          </Field>
          {devices === "group" && (
            <Field label="Device group" htmlFor="st-group">
              <Select
                id="st-group"
                value={groupId}
                onChange={(e) => {
                  setGroupId(e.target.value);
                  setTyped("");
                }}
              >
                <option value="">Choose a group</option>
                {groups.items.map((g) => (
                  <option key={g.id} value={g.id}>
                    {g.name}
                  </option>
                ))}
              </Select>
            </Field>
          )}
          {devices === "tag" && (
            <TextField
              label="Tag"
              value={tag}
              maxLength={64}
              onChange={(e) => {
                setTag(e.target.value);
                setTyped("");
              }}
            />
          )}
          {selecting && picked && counts.current?.counts?.summary !== undefined && (
            <Alert tone={counts.willRun > 0 ? "info" : "warn"} title={`${counts.current.counts.selected ?? 0} in ${counts.current.counts.label ?? "the selection"}`}>
              {counts.current.counts.summary}
              {task?.targets.confirmed !== undefined && counts.willRun > task.targets.confirmed && ` The task was saved for ${task.targets.confirmed}; runs are held until you save it with the new number.`}
            </Alert>
          )}
          {selecting && picked && <TypedCount willRun={counts.willRun} value={typed} onChange={setTyped} disabled={counts.reading} />}
          <Field label="Arguments" htmlFor="st-args" hint="One per line.">
            <textarea id="st-args" className="input font-mono text-sm" rows={2} value={args} onChange={(e) => setArgs(e.target.value)} />
          </Field>
          </>
        )}
        {privateStep && (
          <p className="text-sm text-muted">
            {task.step.software?.action === "uninstall" ? "Uninstalls" : task.step.software?.action === "upgrade" ? "Updates" : "Installs"} the uploaded package {task.step.software?.package}. To change the
            package, deploy it again from the Software page.
          </p>
        )}
        {stepKind === "software" && !privateStep && (
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label="Do" htmlFor="st-sw-action">
              <Select id="st-sw-action" value={swAction} onChange={(e) => setSwAction(e.target.value as typeof swAction)}>
                <option value="install">Install</option>
                <option value="upgrade">Update</option>
                <option value="uninstall">Uninstall</option>
              </Select>
            </Field>
            <Field label="With" htmlFor="st-sw-manager" hint="Windows: winget or Chocolatey. Linux: the system's package manager.">
              <Select id="st-sw-manager" value={swManager} onChange={(e) => setSwManager(e.target.value as typeof swManager)}>
                <option value="system">System package manager (Linux)</option>
                <option value="winget">winget (Windows)</option>
                <option value="chocolatey">Chocolatey (Windows)</option>
              </Select>
            </Field>
            <PackageIdPicker label="Package" source={swManager === "winget" ? "winget" : swManager === "chocolatey" ? "choco" : "apt"} value={swPackage} onChange={setSwPackage} required />
            {swAction === "install" && <TextField label="Version" value={swVersion} onChange={(e) => setSwVersion(e.target.value)} maxLength={64} hint="Empty takes the newest." />}
          </div>
        )}
        {stepKind === "service" && (
          <div className="grid gap-4 sm:grid-cols-3">
            <Field label="Do" htmlFor="st-svc-action">
              <Select id="st-svc-action" value={svcAction} onChange={(e) => setSvcAction(e.target.value as typeof svcAction)}>
                <option value="service_start">Start</option>
                <option value="service_stop">Stop</option>
                <option value="service_restart">Restart</option>
              </Select>
            </Field>
            <TextField label="Service" value={svcName} onChange={(e) => setSvcName(e.target.value)} required maxLength={128} hint="The service's short name, or the systemd unit." />
            <Field label="On" htmlFor="st-svc-platform" required>
              <Select id="st-svc-platform" value={platform} onChange={(e) => setPlatform(e.target.value as typeof platform)} required>
                <option value="">Choose…</option>
                <option value="windows">Windows</option>
                <option value="linux">Linux</option>
              </Select>
            </Field>
          </div>
        )}
        {stepKind === "selftest" && (
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label="Test" htmlFor="st-test-kind" hint="Each drive tests itself in the background and stays usable. A drive reports the result in its own log, which EasyRMM reads with the next hardware reading; a failed test makes the disk Failing.">
              <Select id="st-test-kind" value={testKind} onChange={(e) => setTestKind(e.target.value as typeof testKind)}>
                <option value="short">Short (about two minutes)</option>
                <option value="extended">Extended (minutes to hours)</option>
              </Select>
            </Field>
            <Field label="On" htmlFor="st-test-platform" hint="Needs the right to run drive self-tests, as for a test started by hand. Linux computers need smartctl installed; EasyRMM never installs it. Virtual machines and drives that were not read are skipped.">
              <Select id="st-test-platform" value={platform} onChange={(e) => setPlatform(e.target.value as typeof platform)}>
                <option value="">Windows and Linux</option>
                <option value="windows">Windows only</option>
                <option value="linux">Linux only</option>
              </Select>
            </Field>
          </div>
        )}
        {(stepKind === "restart" || stepKind === "shutdown") && (
          <Field label="On" htmlFor="st-platform" hint="A computer that restarts or shuts down is expected to be offline: no offline alert opens for it for a while. Hold the task to a maintenance window and stagger it so a site does not go down at once.">
            <Select id="st-platform" value={platform} onChange={(e) => setPlatform(e.target.value as typeof platform)}>
              <option value="">Windows and Linux</option>
              <option value="windows">Windows only</option>
              <option value="linux">Linux only</option>
            </Select>
          </Field>
        )}

        <fieldset className="flex flex-col gap-3 rounded-lg border border-line p-3">
          <legend className="px-1 text-xs font-medium text-muted">When</legend>
          <Field label="Repeat" htmlFor="st-kind">
            <Select id="st-kind" value={kind} onChange={(e) => setKind(e.target.value as ScheduleKind)}>
              <option value="once">Once</option>
              <option value="daily">Daily</option>
              <option value="weekly">Weekly</option>
              <option value="monthly">Monthly</option>
              <option value="interval">Every so often</option>
            </Select>
          </Field>
          {kind === "once" && <TextField label="Date" type="date" value={date} onChange={(e) => setDate(e.target.value)} required />}
          {kind !== "interval" && <TextField label="Time" type="time" value={at} onChange={(e) => setAt(e.target.value)} required hint="In the time zone of the site, or of the organization." />}
          {kind === "weekly" && (
            <div role="group" aria-label="Days" className="flex flex-wrap gap-2">
              {DAY_NAMES.map((n, d) => (
                <label key={n} className="flex items-center gap-1 text-sm">
                  <input
                    type="checkbox"
                    checked={days.includes(d)}
                    onChange={(e) => setDays(e.target.checked ? [...days, d].sort() : days.filter((x) => x !== d))}
                  />
                  {n}
                </label>
              ))}
            </div>
          )}
          {kind === "monthly" && (
            <TextField
              label="Day of the month"
              type="number"
              min={1}
              max={31}
              value={dayOfMonth}
              onChange={(e) => setDayOfMonth(Number(e.target.value))}
              hint="In a shorter month, the last day."
            />
          )}
          {kind === "interval" && <TextField label="Every (minutes)" type="number" min={5} max={10080} value={every} onChange={(e) => setEvery(Number(e.target.value))} />}
        </fieldset>

        <div className="grid gap-4 sm:grid-cols-2">
          <Field label="If the server was down at that time" htmlFor="st-rule" hint="A long outage runs at most once, never once per missed time.">
            <Select id="st-rule" value={rule} onChange={(e) => setRule(e.target.value as MissedRunRule)}>
              <option value="skip">Skip it</option>
              <option value="run_asap">Run as soon as the server is back</option>
            </Select>
          </Field>
          <TextField
            label="Wait for an offline device (hours)"
            type="number"
            min={1}
            max={168}
            value={waitHours}
            onChange={(e) => setWaitHours(Number(e.target.value))}
            hint="Each job waits this long for a device that is offline."
          />
        </div>
        <fieldset className="grid gap-4 sm:grid-cols-2">
          <legend className="mb-1 text-sm font-medium">Maintenance window</legend>
          <Field label="Only run in the window" htmlFor="st-window" hint="The task is skipped, with a note in its history, if the window is closed when it fires. With a window and no site, it reaches the window's site.">
            <Select id="st-window" value={windowId} onChange={(e) => setWindowId(e.target.value)}>
              <option value="">Any time</option>
              {(windows.data?.windows ?? []).map((w) => (
                <option key={w.id} value={w.id}>
                  {w.siteName ? `${w.siteName}: ` : ""}
                  {w.name}
                </option>
              ))}
            </Select>
          </Field>
          <TextField
            label="Stagger starts over (minutes)"
            type="number"
            min={0}
            max={1440}
            value={stagger}
            onChange={(e) => setStagger(Number(e.target.value))}
            hint="A site's devices start one after another over this long, so they never restart at once. 0 starts them together."
            error={fieldError(save.error, "staggerMinutes")}
          />
          <label className="flex items-center gap-2 text-sm sm:col-span-2">
            <input type="checkbox" className="size-4 accent-accent" checked={onlyOnline} onChange={(e) => setOnlyOnline(e.target.checked)} />
            Only devices that are online when it starts (offline ones get no job)
          </label>
        </fieldset>
        <p className="text-xs text-muted">
          Saving asks you to confirm a second factor. The task runs with your permissions, checked again at every run.
        </p>
        <InlineError error={save.error} fields={["name", "schedule", "windowId", "staggerMinutes", "scriptId"]} />
        <div className="flex justify-end gap-2">
          <Button type="button" onClick={onClose}>
            Close
          </Button>
          <Button type="submit" variant="primary" loading={save.isPending}>
            Save
          </Button>
        </div>
      </form>
    </Dialog>
  );
}
