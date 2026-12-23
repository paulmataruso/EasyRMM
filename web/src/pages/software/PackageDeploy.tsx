import { useCallback, useState, type FormEvent } from "react";
import { Link } from "react-router";
import { api, fieldError } from "../../api/client";
import { useApiMutation, useList, useSites } from "../../api/hooks";
import type { CatalogEntry, Device, DeviceGroup, PackageDeployInput, PackageDeployment, PackageDeployResult, ScheduledTask, ScheduledTaskInput, SoftwareVerb } from "../../api/types";
import { DevicePicker, otherDevices } from "../../components/DevicePicker";
import { Dialog } from "../../components/Dialog";
import { Badge, Button, EmptyState, ErrorState, Field, InlineError, SelectField, Spinner, TableWrap, TextField } from "../../components/ui";
import { formatDateTime, plural } from "../../lib/format";
import { TimeoutField } from "../scripts/parts";
import { WAIT_OPTIONS } from "../scripts/scriptText";
import { DEPLOY_STATUS, SKIP_REASONS } from "./softwareCatalogText";
import { DEFAULT_SOFTWARE_TIMEOUT, VERBS } from "./softwareText";

type Target = "devices" | "site" | "group";

const platformOf = (e: CatalogEntry) => (e.installerType === "deb" || e.installerType === "rpm" ? "linux" : "windows");

/** Puts an uploaded package on devices, a site or a device group, now or once at a chosen time (ADR-0119). */
export function DeployDialog({ entry, onClose }: { entry: CatalogEntry; onClose: () => void }) {
  const platform = platformOf(entry);
  const [action, setAction] = useState<SoftwareVerb>("install");
  const [target, setTarget] = useState<Target>("devices");
  const [deviceIds, setDeviceIds] = useState<Set<string>>(new Set());
  const [siteId, setSiteId] = useState("");
  const [groupId, setGroupId] = useState("");
  const [later, setLater] = useState(false);
  const [date, setDate] = useState("");
  const [at, setAt] = useState("22:00");
  const [timeoutSeconds, setTimeoutSeconds] = useState(DEFAULT_SOFTWARE_TIMEOUT);
  const [waitHours, setWaitHours] = useState(24);
  const [problem, setProblem] = useState("");
  const sites = useSites(entry.organizationId);
  const groups = useList<DeviceGroup>(target === "group" && siteId ? `/sites/${siteId}/device-groups` : null);
  const devices = useList<Device>(later && target === "group" ? "/devices" : null);
  const removable = entry.installerType !== "exe" || !!entry.uninstallRun;
  const classify = useCallback(
    (d: Device) => (d.organizationId === entry.organizationId && d.platform === platform ? d.canManageSoftware : null),
    [entry.organizationId, platform],
  );

  const deploy = useApiMutation((input: PackageDeployInput) => api.post<PackageDeployResult>(`/software/packages/${entry.id}/deploy`, input), {
    invalidate: ["/jobs", "/job-runs", `/software/packages/${entry.id}/deployments`],
  });
  const schedule = useApiMutation((input: ScheduledTaskInput) => api.post<ScheduledTask>("/scheduled-tasks", input), {
    invalidate: ["/scheduled-tasks"],
  });
  const error = deploy.error ?? schedule.error;
  const busy = deploy.isPending || schedule.isPending;

  function submit(ev: FormEvent) {
    ev.preventDefault();
    setProblem("");
    if (target === "devices" && deviceIds.size === 0) return setProblem("Choose at least one device.");
    if (target !== "devices" && !siteId) return setProblem("Choose a site.");
    if (target === "group" && !groupId) return setProblem("Choose a device group.");
    if (!later) {
      deploy.mutate({
        action,
        timeoutSeconds,
        waitHours,
        ...(target === "devices" ? { deviceIds: [...deviceIds] } : target === "site" ? { siteId } : { groupId }),
      });
      return;
    }
    // A scheduled task takes devices or a whole site; a group is the devices it has now.
    const ids =
      target === "devices" ? [...deviceIds] : target === "group" ? devices.items.filter((d) => d.deviceGroupId === groupId && classify(d)).map((d) => d.id) : [];
    if (target === "group" && ids.length === 0) return setProblem("That group has no device that can take this package.");
    schedule.mutate({
      name: `${VERBS[action]} ${entry.name}`.slice(0, 200),
      organizationId: entry.organizationId,
      siteId: target === "devices" ? null : siteId,
      stepKind: "software",
      step: {
        software: {
          action,
          manager: "private",
          package: entry.identifier,
          packageId: entry.id,
          sha256: entry.sha256,
          installerType: entry.installerType,
          size: entry.fileSize,
        },
      },
      scriptArgs: [],
      deviceIds: ids,
      schedule: { kind: "once", date, at },
      missedRunRule: "run_asap",
      waitHours,
      windowId: null,
      staggerMinutes: 0,
      onlyIfOnline: false,
    });
  }

  const done = deploy.data;
  return (
    <Dialog open onClose={onClose} size="lg" title={`Deploy ${entry.name}`} dismissible={!busy}
      description={`A .${entry.installerType} package for ${platform === "linux" ? "Linux" : "Windows"} devices.`}>
      {schedule.data ? (
        <div className="flex flex-col gap-3 text-sm">
          <p>
            Scheduled as <Link to="/scheduled" className="text-accent underline">{schedule.data.name}</Link>.
          </p>
          <div className="flex justify-end">
            <Button onClick={onClose}>Close</Button>
          </div>
        </div>
      ) : done ? (
        <div className="flex flex-col gap-3 text-sm">
          <p>{done.devices > 0 ? `Started on ${plural(done.devices, "device")}.` : "No device could take the package, so nothing was started."}</p>
          {done.jobs.length > 0 && (
            <p className="flex flex-wrap gap-3">
              {done.jobs.map((id, i) => (
                <Link key={id} to={`/jobs/${id}`} className="text-accent underline">
                  Open job{done.jobs.length > 1 ? ` ${i + 1}` : ""}
                </Link>
              ))}
            </p>
          )}
          {done.skipped.length > 0 && (
            <TableWrap>
              <table className="table-base">
                <thead>
                  <tr>
                    <th>Left out</th>
                    <th>Why</th>
                  </tr>
                </thead>
                <tbody>
                  {done.skipped.map((s) => (
                    <tr key={s.deviceId}>
                      <td>{s.name}</td>
                      <td>{SKIP_REASONS[s.reason]}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
          <div className="flex justify-end">
            <Button onClick={onClose}>Close</Button>
          </div>
        </div>
      ) : (
        <form onSubmit={submit} noValidate className="flex flex-col gap-3.5">
          <div className="grid gap-3.5 sm:grid-cols-2">
            <SelectField label="Action" value={action} onChange={(e) => setAction(e.target.value as SoftwareVerb)} error={fieldError(error, "action")}>
              <option value="install">Install</option>
              <option value="upgrade">Update</option>
              <option value="uninstall" disabled={!removable}>
                {removable ? "Uninstall" : "Uninstall (add an uninstall command first)"}
              </option>
            </SelectField>
            <SelectField label="To" value={target} onChange={(e) => setTarget(e.target.value as Target)}>
              <option value="devices">Chosen devices</option>
              <option value="site">A site</option>
              <option value="group">A device group</option>
            </SelectField>
          </div>
          {target !== "devices" && (
            <div className="grid gap-3.5 sm:grid-cols-2">
              <SelectField label="Site" value={siteId} onChange={(e) => { setSiteId(e.target.value); setGroupId(""); }}>
                <option value="">Choose…</option>
                {sites.items.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name}
                  </option>
                ))}
              </SelectField>
              {target === "group" && (
                <SelectField label="Device group" value={groupId} onChange={(e) => setGroupId(e.target.value)} disabled={!siteId}>
                  <option value="">Choose…</option>
                  {groups.items.map((g) => (
                    <option key={g.id} value={g.id}>
                      {g.name}
                    </option>
                  ))}
                </SelectField>
              )}
            </div>
          )}
          {target === "devices" && (
            <DevicePicker
              classify={classify}
              selected={deviceIds}
              onChange={setDeviceIds}
              error={fieldError(error, "deviceIds")}
              empty={{ title: "No devices to choose from", body: "This organization has no device with the EasyRMM agent that can run this package." }}
              excluded={(n) => `${otherDevices(n).devices} not listed: your role does not manage software there.`}
            />
          )}
          <fieldset className="flex flex-col gap-2 text-sm">
            <legend className="mb-1.5 text-xs font-medium text-muted">When</legend>
            <label className="flex items-center gap-2">
              <input type="radio" name="deploy-when" className="size-4 accent-accent" checked={!later} onChange={() => setLater(false)} />
              Now
            </label>
            <label className="flex items-center gap-2">
              <input type="radio" name="deploy-when" className="size-4 accent-accent" checked={later} onChange={() => setLater(true)} />
              Once, at a chosen time
            </label>
          </fieldset>
          {later && (
            <div className="grid gap-3.5 sm:grid-cols-2">
              <TextField label="Date" type="date" value={date} onChange={(e) => setDate(e.target.value)} required />
              <TextField label="Time" type="time" value={at} onChange={(e) => setAt(e.target.value)} required hint="In the time zone of the site, or of the organization." />
            </div>
          )}
          <div className="grid gap-3.5 sm:grid-cols-2">
            {!later && <TimeoutField label="Timeout" value={timeoutSeconds} onChange={setTimeoutSeconds} error={fieldError(error, "timeoutSeconds")} />}
            <Field label="Wait for offline devices" htmlFor="deploy-wait">
              <select id="deploy-wait" className="input" value={waitHours} onChange={(e) => setWaitHours(Number(e.target.value))}>
                {WAIT_OPTIONS.map(([h, label]) => (
                  <option key={h} value={h}>
                    {label}
                  </option>
                ))}
              </select>
            </Field>
          </div>
          {problem && <p className="text-xs text-danger">{problem}</p>}
          <InlineError error={error} fields={["action", "deviceIds", "timeoutSeconds"]} />
          <div className="flex justify-end gap-2 border-t border-line pt-3">
            <Button onClick={onClose} disabled={busy}>
              Cancel
            </Button>
            <Button type="submit" variant={action === "uninstall" ? "danger" : "primary"} loading={busy}>
              {later ? "Schedule" : VERBS[action]}
            </Button>
          </div>
        </form>
      )}
    </Dialog>
  );
}

/** Where a package stands on each device it was sent to. */
export function ResultsDialog({ entry, onClose }: { entry: CatalogEntry; onClose: () => void }) {
  const list = useList<PackageDeployment>(`/software/packages/${entry.id}/deployments`, undefined, { refetchInterval: 10_000 });
  return (
    <Dialog open onClose={onClose} size="lg" title={`Where ${entry.name} is`} description="The latest job on each device. Open a job for its output.">
      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState title="Not deployed yet" compact>
          Deploy it, or add a policy for it.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Device</th>
                <th>Result</th>
                <th>Exit code</th>
                <th>When</th>
                <th className="w-0">
                  <span className="sr-only">Job</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {list.items.map((d) => (
                <tr key={d.deviceId}>
                  <td>
                    <div className="font-medium text-fg">{d.deviceName}</div>
                    <div className="text-xs text-muted">{d.siteName}</div>
                  </td>
                  <td>
                    <Badge tone={DEPLOY_STATUS[d.status].tone}>{DEPLOY_STATUS[d.status].label}</Badge>
                    {d.error && <div className="max-w-xs text-xs text-muted">{d.error}</div>}
                  </td>
                  <td className="tabular-nums">{d.exitCode ?? "-"}</td>
                  <td className="text-xs">{formatDateTime(d.finishedAt ?? d.createdAt)}</td>
                  <td>
                    <Link to={`/jobs/${d.jobId}`} className="text-accent underline" aria-label={`Open the job on ${d.deviceName}`}>
                      Log
                    </Link>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
    </Dialog>
  );
}
