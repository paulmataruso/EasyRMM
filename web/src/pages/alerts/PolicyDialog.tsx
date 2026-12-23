import { useEffect, useId, useState, type FormEvent } from "react";
import { api, fieldError } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { AlertKind, AlertPolicy, AlertPolicyInput, AlertSeverity, DiskCheck, LogDetection, ScriptLevel } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, cx, Field, InlineError, Input, KeyValueList, Segmented, SelectField, TextareaField, TextField } from "../../components/ui";
import { plural } from "../../lib/format";
import { CHECK_NAMES, CHECKS, conditionText, DEGRADATION_KINDS, degradation, KIND_NAMES, KINDS, LOG_DETECTION_KEYS, LOG_DETECTIONS, policyScope, POLICY_LIMITS } from "./alertText";
import { SlowDevices, slowText, WAITS_FOR_INTERVAL } from "./SlowDevices";

const FIELDS = ["name", "description", "kind", "checkName", "threshold", "minutes", "severity"];

const SEVERITIES: { value: AlertSeverity; label: string }[] = [
  { value: "warning", label: "Warning" },
  { value: "critical", label: "Critical" },
];

const DEFAULT_THRESHOLD: Record<AlertKind, number> = { offline: 0, cpu: 95, memory: 95, disk: 90, disk_health: 0, battery: 40, hardware_errors: 1, raid_degraded: 1, server_hardware: 1, warranty: 30, os_support: 60, battery_falling: 5, disk_wear_rising: 5, disk_errors_rising: 5, remote_down: 0, agent_silent: 0, repair_failed: 0, agent_tamper: 0, compliance_fix_failed: 0, compliance_scan_stale: 0, patching_agent_missing: 0, clock_skew: 0, log_cleared: 0, log: 20 };

const MINUTES_LABEL: Partial<Record<AlertKind, string>> = {
  offline: "Without a check-in for",
  remote_down: "Not connected for",
  agent_silent: "Silent for",
};

const MINUTES_HELP: Partial<Record<AlertKind, string>> = {
  offline: "A device is checked in while its EasyRMM agent or MeshAgent is connected.",
  remote_down: "Opens when the EasyRMM agent checks in but MeshAgent is not connected to MeshCentral for this long, and resolves when MeshCentral sees it connected.",
  agent_silent: "Opens when MeshCentral sees MeshAgent connected but the EasyRMM agent has not checked in for this long, and resolves when it checks in.",
};

/** Warranty and operating system support: the threshold is days before the date (ADR-0118). */
const isDated = (k: AlertKind) => k === "warranty" || k === "os_support";

/** The kinds that take minutes and no threshold: no check-in, remote access down, EasyRMM agent silent (ADR-0069). */
const MINUTES_ONLY: AlertKind[] = ["offline", "remote_down", "agent_silent"];

/** Each disk health check's threshold when chosen: the shared policies' defaults (ADR-0065, "Alerts"); 60 °C when a
 * temperature check is given one instead of each drive's own limit. */
const CHECK_THRESHOLD: Record<DiskCheck, number> = { failing: 0, errors: 1, pending: 1, wear: 90, temperature: 60 };

/** What a disk health check's threshold counts, beside its field. */
const CHECK_UNITS: Record<DiskCheck, string> = { failing: "", errors: "sectors and errors", pending: "sectors", wear: "% used", temperature: "°C" };

/** The server's words for a threshold out of range (monitoring/policies.go). */
const CHECK_RANGE: Record<DiskCheck, string> = {
  failing: "",
  errors: "Use a count from 1 to 100.",
  pending: "Use a count from 1 to 100.",
  wear: "Use a percentage from 1 to 100.",
  temperature: "Use 1 to 100 °C, or the drive's own limit.",
};

/** What a disk health check watches, and when its alert resolves. */
function checkHelp(check: DiskCheck, driveLimit: boolean): string {
  switch (check) {
    case "failing":
      return "The drive's own verdict: SMART status threshold exceeded, a pre-fail attribute at or below its threshold, or an NVMe critical warning about its spare, reliability, read-only media or volatile memory backup. One alert per disk; it resolves after two readings that are not failing.";
    case "errors":
      return "Reallocated sectors plus NVMe media errors, 1 to 100. These counts only rise, so the alert stays until the disk is replaced or the threshold is raised: acknowledge it rather than resolve it.";
    case "pending":
      return "Pending plus offline-uncorrectable sectors, 1 to 100. These fall again as the drive reallocates or reads them; the alert resolves after two readings below the threshold.";
    case "wear":
      return "The percentage of its rated endurance a disk has used, 1 to 100. Wear only rises, so the alert stays until the disk is replaced or the threshold is raised: acknowledge it rather than resolve it.";
    case "temperature":
      return driveLimit
        ? "Every reading in that time, at least two, at or over each drive's own temperature limit; a drive that reports no limit is not checked. It resolves after two readings 5 °C below the limit. Disks are read every 30 minutes, so that time is 60 to 1,440 minutes."
        : "Every reading in that time, at least two, at or above the temperature. It resolves after two readings 5 °C below it. Disks are read every 30 minutes, so that time is 60 to 1,440 minutes.";
  }
}

/** "a disk's own verdict is failing": a condition in the middle of a sentence, its units kept as they are. */
const lowerFirst = (s: string) => (s ? s[0]!.toLowerCase() + s.slice(1) : s);

/** Whether the caller can write policies somewhere, so the page offers "New policy". */
export function useCanWritePolicies(): boolean {
  const { can, session } = useAuth();
  return session?.isSuperAdmin === true || can("monitoring.manage");
}

/** Adds a policy, or edits or deletes one. */
/** Where a new policy goes when the page fixes it (an organization's or site's page, or Settings for shared ones). */
export interface PolicyScopeFixed {
  level: ScriptLevel;
  organizationId: string | null;
  siteId: string | null;
  /** What the scope is called in the summary: the organization's or site's name. */
  name: string;
}

export function PolicyDialog({ open, onClose, policy, fixed }: { open: boolean; onClose: () => void; policy?: AlertPolicy; fixed: PolicyScopeFixed }) {
  const { session } = useAuth();
  const toast = useToast();
  const thresholdId = useId();
  const minutesId = useId();
  const severityId = useId();

  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [kind, setKind] = useState<AlertKind>("cpu");
  const [checkName, setCheckName] = useState<DiskCheck>("failing");
  const [detection, setDetection] = useState<LogDetection>("log_cleared");
  // A temperature check without a threshold uses each drive's own limit.
  const [driveLimit, setDriveLimit] = useState(true);
  const [threshold, setThreshold] = useState("95");
  const [minutes, setMinutes] = useState("15");
  const [severity, setSeverity] = useState<AlertSeverity>("warning");
  const [enabled, setEnabled] = useState(true);
  const [missing, setMissing] = useState<Record<string, string>>({});
  const [confirmDelete, setConfirmDelete] = useState(false);

  useEffect(() => {
    if (!open) return;
    setName(policy?.name ?? "");
    setDescription(policy?.description ?? "");
    const k = policy?.kind ?? "cpu";
    const check = k === "disk_health" ? ((policy?.checkName as DiskCheck | null) ?? "failing") : "failing";
    setKind(k);
    setCheckName(check);
    setDetection(k === "log" ? ((policy?.checkName as LogDetection | null) ?? "log_cleared") : "log_cleared");
    setDriveLimit(k !== "disk_health" || check !== "temperature" || policy?.threshold === null);
    setThreshold(String(policy?.threshold ?? (k === "disk_health" ? CHECK_THRESHOLD[check] : DEFAULT_THRESHOLD[k])));
    setMinutes(String(policy?.minutes ?? 15));
    if (k === "log" && policy && !LOG_DETECTIONS[policy.checkName as LogDetection]?.counted) setMinutes("10");
    setSeverity(policy?.severity ?? "warning");
    setEnabled(policy?.enabled ?? true);
    setMissing({});
  }, [open, policy]);


  const save = useApiMutation(
    (input: AlertPolicyInput) =>
      policy
        ? api.patch<AlertPolicy>(`/alert-policies/${policy.id}`, {
            name: input.name,
            description: input.description,
            kind: input.kind,
            ...((input.kind === "disk_health" || input.kind === "log") && { checkName: input.checkName }),
            threshold: input.threshold,
            // A change leaves out a null threshold, so the drive's own limit is asked for by name.
            ...(input.kind === "disk_health" && input.checkName === "temperature" && input.threshold === null && { driveLimit: true }),
            minutes: input.minutes,
            severity: input.severity,
            enabled: input.enabled,
          })
        : api.post<AlertPolicy>("/alert-policies", input),
    {
      invalidate: ["/alert-policies", "/alerts", "/audit"],
      onSuccess: (p) => {
        toast.success(policy ? `Saved ${p.name}.` : `Added ${p.name}. It is checked every minute.`);
        onClose();
        // A policy that waits longer on some devices, because of their heartbeat interval, says so (ADR-0058).
        if (WAITS_FOR_INTERVAL.includes(p.kind)) {
          api
            .get<{ total: number }>(`/alert-policies/${p.id}/slow-devices`)
            .then((r) => r.total > 0 && toast.info(slowText(r.total, p.minutes)))
            .catch(() => undefined);
        }
      },
    },
  );
  const remove = useApiMutation(() => api.del(`/alert-policies/${policy?.id ?? ""}`), {
    invalidate: ["/alert-policies", "/alerts", "/audit"],
    onSuccess: () => {
      toast.success(`Deleted ${policy?.name ?? "the policy"}.`);
      setConfirmDelete(false);
      onClose();
    },
  });
  useEffect(() => {
    if (open) {
      save.reset();
      remove.reset();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  const edited = (field: string) =>
    setMissing((m) => {
      if (!(field in m)) return m;
      const { [field]: _gone, ...rest } = m;
      return rest;
    });
  const err = (field: string) => missing[field] ?? fieldError(save.error, field);

  const offline = MINUTES_ONLY.includes(kind);
  const diskHealth = kind === "disk_health";
  // A log policy names a detection; only a counted one (failed sign-ins) takes a threshold and minutes.
  const logKind = kind === "log";
  const counted = logKind && LOG_DETECTIONS[detection].counted !== undefined;
  // Battery wear and hardware errors are judged on each report: a percentage or a count, and no minutes.
  const rising = DEGRADATION_KINDS.includes(kind);
  const hardware = kind === "battery" || kind === "hardware_errors" || kind === "raid_degraded" || kind === "server_hardware" || rising || isDated(kind);
  const maxThreshold = kind === "hardware_errors" || kind === "raid_degraded" || kind === "server_hardware" || kind === "disk_errors_rising" || logKind ? 1000 : isDated(kind) ? 730 : 100;
  const temperature = diskHealth && checkName === "temperature";
  // Offline and the failing check take no threshold; a temperature check none when it uses each drive's own limit.
  const noThreshold = offline || (logKind && !counted) || (diskHealth && (checkName === "failing" || (temperature && driveLimit)));
  // Disk checks other than temperature take the reading interval as their minutes.
  const showMinutes = (!diskHealth && !hardware && (!logKind || counted)) || temperature;
  const thresholdN = Number(threshold);
  const minutesN = Number(minutes);
  const minMinutes = offline ? POLICY_LIMITS.minOfflineMinutes : temperature ? POLICY_LIMITS.minTemperatureMinutes : 1;
  const validThreshold = noThreshold || (Number.isInteger(thresholdN) && thresholdN >= 1 && thresholdN <= maxThreshold);
  const validMinutes = !showMinutes || (Number.isInteger(minutesN) && minutesN >= minMinutes && minutesN <= POLICY_LIMITS.maxMinutes);
  const sentThreshold = noThreshold ? null : thresholdN;
  const sentMinutes = showMinutes ? minutesN : logKind ? 1 : POLICY_LIMITS.diskMinutes;

  /** Chooses a detection, with its default severity and, when it counts, its default threshold and minutes. */
  function chooseDetection(d: LogDetection) {
    setDetection(d);
    const info = LOG_DETECTIONS[d];
    setSeverity(info.severity);
    if (info.counted) {
      setThreshold(String(info.counted.threshold));
      setMinutes(String(info.counted.minutes));
    }
    edited("checkName");
    edited("threshold");
    edited("minutes");
  }

  /** Chooses a disk health check, with its default threshold (and an hour for a temperature check). */
  function chooseCheck(c: DiskCheck) {
    setCheckName(c);
    setThreshold(String(CHECK_THRESHOLD[c]));
    if (c === "temperature") {
      setDriveLimit(true);
      if (!(Number(minutes) >= POLICY_LIMITS.minTemperatureMinutes)) setMinutes(String(POLICY_LIMITS.minTemperatureMinutes));
    }
    edited("checkName");
    edited("threshold");
    edited("minutes");
  }

  function submit(e: FormEvent) {
    e.preventDefault();
    const m: Record<string, string> = {};
    if (!name.trim()) m.name = "Enter a name.";
    if (!validThreshold) m.threshold = diskHealth
        ? CHECK_RANGE[checkName]
        : kind === "hardware_errors" || kind === "raid_degraded" || kind === "server_hardware" || kind === "disk_errors_rising"
          || logKind
          ? "Use a whole count from 1 to 1,000."
          : isDated(kind) ? "Use a whole number of days from 1 to 730." : "Use a whole percentage from 1 to 100.";
    if (!validMinutes) m.minutes = `Use ${minMinutes} to 1,440 minutes.`;
    setMissing(m);
    if (Object.keys(m).length > 0) return;
    save.mutate({
      organizationId: fixed.organizationId,
      siteId: fixed.siteId,
      name: name.trim(),
      description: description.trim(),
      kind,
      ...(diskHealth && { checkName }),
      ...(logKind && { checkName: detection }),
      threshold: sentThreshold,
      minutes: sentMinutes,
      severity,
      enabled,
    });
  }

  const thresholdField = (label: string, unit: string) => (
    <Field label={label} htmlFor={thresholdId} error={err("threshold")}>
      <div className="flex items-center gap-1.5">
        <Input
          id={thresholdId}
          type="number"
          inputMode="numeric"
          min={1}
          max={100}
          step={1}
          value={threshold}
          aria-invalid={err("threshold") ? true : undefined}
          onChange={(e) => {
            setThreshold(e.target.value);
            edited("threshold");
          }}
          className="w-20 tabular-nums"
        />
        <span className="text-sm whitespace-nowrap text-muted">{unit}</span>
      </div>
    </Field>
  );
  const minutesField = (
    <Field label={MINUTES_LABEL[kind] ?? "For"} htmlFor={minutesId} error={err("minutes")}>
      <div className="flex items-center gap-1.5">
        <Input
          id={minutesId}
          type="number"
          inputMode="numeric"
          min={minMinutes}
          max={POLICY_LIMITS.maxMinutes}
          step={1}
          value={minutes}
          aria-invalid={err("minutes") ? true : undefined}
          onChange={(e) => {
            setMinutes(e.target.value);
            edited("minutes");
          }}
          className="w-20 tabular-nums"
        />
        <span className="text-sm text-muted">minutes</span>
      </div>
    </Field>
  );

  const scope = policy
    ? policyScope(policy)
    : fixed.level === "shared"
      ? "Every device"
      : fixed.name;
  const summary =
    validThreshold && validMinutes
      ? `${enabled ? "Raises" : "Once turned on, raises"} a ${severity} alert ${scope ? `on ${scope === "Every device" ? "any device" : `a device in ${scope}`} ` : ""}when: ${lowerFirst(conditionText({ kind, checkName: logKind ? detection : checkName, threshold: sentThreshold, minutes: sentMinutes }))}.`
      : null;

  return (
    <>
      <Dialog
        open={open && !confirmDelete}
        onClose={onClose}
        title={policy ? `Edit ${policy.name}` : "New alert policy"}
        description={policy ? undefined : "Checked every minute against the devices it covers."}
      >
        <form onSubmit={submit} noValidate className="flex flex-col gap-3.5">
          <TextField
            label="Name"
            required
            value={name}
            maxLength={POLICY_LIMITS.name}
            onChange={(e) => {
              setName(e.target.value);
              edited("name");
            }}
            error={err("name")}
            autoFocus
          />
          <KeyValueList
            narrow
            items={[["Applies to", <span key="s">{policy ? policyScope(policy) : fixed.level === "shared" ? "Every device" : fixed.name}</span>]]}
          />

          <div className={cx("grid grid-cols-1 gap-3", diskHealth || logKind ? "sm:grid-cols-2" : "sm:grid-cols-[minmax(0,1fr)_auto_auto]")}>
            <SelectField
              label="Watch for"
              value={kind}
              onChange={(e) => {
                const k = e.target.value as AlertKind;
                setKind(k);
                if (k === "log") {
                  if (kind !== "log") chooseDetection(detection);
                } else if (k === "disk_health") {
                  if (kind !== "disk_health") chooseCheck(checkName);
                } else if (MINUTES_ONLY.includes(kind) || kind === "disk_health" || k === "battery" || k === "hardware_errors" || k === "raid_degraded" || k === "server_hardware" || kind === "battery" || kind === "hardware_errors" || kind === "raid_degraded" || kind === "server_hardware" || DEGRADATION_KINDS.includes(k) || DEGRADATION_KINDS.includes(kind) || isDated(k) || isDated(kind)) {
                  setThreshold(String(DEFAULT_THRESHOLD[k]));
                }
                edited("threshold");
                edited("minutes");
              }}
              error={err("kind")}
            >
              {KINDS.map((k) => (
                <option key={k} value={k}>
                  {KIND_NAMES[k]}
                </option>
              ))}
            </SelectField>
            {logKind ? (
              <SelectField label="Detection" value={detection} onChange={(e) => chooseDetection(e.target.value as LogDetection)} error={err("checkName")}>
                {LOG_DETECTION_KEYS.map((d) => (
                  <option key={d} value={d}>
                    {LOG_DETECTIONS[d].name}
                  </option>
                ))}
              </SelectField>
            ) : diskHealth ? (
              <SelectField label="Check" value={checkName} onChange={(e) => chooseCheck(e.target.value as DiskCheck)} error={err("checkName")}>
                {CHECKS.map((c) => (
                  <option key={c} value={c}>
                    {CHECK_NAMES[c]}
                  </option>
                ))}
              </SelectField>
            ) : (
              <>
                {!offline && thresholdField(isDated(kind) ? "Days before the date" : kind === "raid_degraded" || kind === "server_hardware" ? "Failing items" : kind === "hardware_errors" ? "Uncorrected errors" : rising ? "Rise of at least" : "At or above", kind === "raid_degraded" || kind === "server_hardware" ? "failing" : kind === "hardware_errors" ? "errors" : rising ? degradation(kind).unit : kind === "battery" ? "% worn" : isDated(kind) ? "days" : "%")}
                {!hardware && minutesField}
              </>
            )}
          </div>
          {counted && (
            <div className="flex flex-wrap items-start gap-3">
              {thresholdField("At least", "matches")}
              {minutesField}
            </div>
          )}
          {diskHealth && checkName !== "failing" && (
            <div className="flex flex-wrap items-start gap-3">
              {temperature && (
                <SelectField
                  label="At or above"
                  value={driveLimit ? "limit" : "degrees"}
                  onChange={(e) => {
                    setDriveLimit(e.target.value === "limit");
                    edited("threshold");
                  }}
                >
                  <option value="limit">The drive's own limit</option>
                  <option value="degrees">A temperature</option>
                </SelectField>
              )}
              {!noThreshold && thresholdField(temperature ? "Temperature" : "At or above", CHECK_UNITS[checkName])}
              {temperature && minutesField}
            </div>
          )}
          <p className="-mt-1.5 text-xs text-muted">
            {offline
              ? `${MINUTES_HELP[kind] ?? ""} 3 to 1,440 minutes.`
              : isDated(kind)
                ? "Opens when the date on the device's asset record is this many days away or less, and stays open once it has passed. Resolves when the date moves further off. A device with no date opens nothing. 1 to 730."
                : logKind
                ? `${LOG_DETECTIONS[detection].matches} The alert counts further matches and resolves after 7 days with none.${counted ? " Matches are counted by the events' own times, 1 to 1,440 minutes." : ""}`
                : diskHealth
                ? checkHelp(checkName, driveLimit)
                : rising
                  ? `Opens when the hardware history shows a rise of at least this much over the last ${degradation(kind).window}, whatever the level is today. Resolves when the rise is no longer inside that time. 1 to ${degradation(kind).max.toLocaleString()}.`
                  : kind === "battery"
                  ? "Opens when a battery has lost this percentage of its design capacity, and resolves when it is 2 points under it. Read from each report the agent sends, every 30 minutes."
                  : kind === "server_hardware"
                    ? "Opens when this many power supplies, fans, temperatures, memory modules, batteries or storage controllers that the server's management controller reports over Redfish are in a failing state, and resolves when none is. Read when the site's BMC reader reads the controller, every 30 minutes. 1 to 1,000."
                  : kind === "raid_degraded"
                    ? "Opens when this many RAID arrays, virtual drives or drives are in a failing state, and resolves when none is. Read from each hardware report, every 30 minutes. 1 to 1,000."
                  : kind === "hardware_errors"
                    ? "Opens when the computer has this many uncorrected hardware errors: memory errors the kernel counted since it started, or Windows hardware error events of the last 7 days. Resolves when the count falls under it. 1 to 1,000."
                    : `Every measurement in that time must reach the percentage${kind === "disk" ? " on the fullest filesystem" : ""}, and the alert resolves after 5 quiet minutes. 1 to 1,440 minutes.`}
          </p>

          {policy && WAITS_FOR_INTERVAL.includes(policy.kind) && <SlowDevices policyId={policy.id} minutes={policy.minutes} />}

          <div className="flex flex-wrap items-center justify-between gap-3">
            <div className="flex items-center gap-2.5">
              <span id={severityId} className="text-sm font-medium">
                Severity
              </span>
              <Segmented label="Severity" options={SEVERITIES} value={severity} onChange={setSeverity} />
            </div>
            <label className="flex items-center gap-2 text-sm">
              <input type="checkbox" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} className="size-4 accent-accent" />
              Turned on
            </label>
          </div>

          <TextareaField
            label="Description"
            value={description}
            maxLength={POLICY_LIMITS.description}
            onChange={(e) => setDescription(e.target.value)}
            error={err("description")}
            hint="What to check when it fires. Shown in the policy list."
            rows={2}
          />

          {summary && (
            <p className="rounded-md bg-raised px-3 py-2 text-sm text-fg" aria-live="polite">
              {summary}
            </p>
          )}

          <InlineError error={save.error} fields={FIELDS} />
          <div className="flex flex-wrap items-center justify-between gap-2 pt-1">
            <div>
              {policy?.canEdit && (
                <Button variant="danger-ghost" onClick={() => setConfirmDelete(true)}>
                  Delete policy
                </Button>
              )}
            </div>
            <div className="flex gap-2">
              <Button onClick={onClose}>Cancel</Button>
              <Button type="submit" variant="primary" loading={save.isPending}>
                {policy ? "Save changes" : "Add policy"}
              </Button>
            </div>
          </div>
        </form>
      </Dialog>
      {policy && (
        <ConfirmDialog
          open={open && confirmDelete}
          onClose={() => setConfirmDelete(false)}
          onConfirm={() => remove.mutate()}
          title={`Delete ${policy.name}?`}
          confirmLabel="Delete policy"
          tone="danger"
          loading={remove.isPending}
          error={remove.error}
        >
          {policy.activeAlerts > 0
            ? `Its ${plural(policy.activeAlerts, "active alert")} resolve now. Resolved alerts keep its name.`
            : "Alerts it raised before keep its name."}
        </ConfirmDialog>
      )}
    </>
  );
}
