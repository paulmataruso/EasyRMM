import { useCallback, useId, useState, type FormEvent } from "react";
import { Link, useNavigate } from "react-router";
import { Play } from "lucide-react";
import { api, ApiError, fieldError } from "../../api/client";
import { useApiMutation, useList } from "../../api/hooks";
import type { Device, Job, JobInput, Script } from "../../api/types";
import { DevicePicker, otherDevices } from "../../components/DevicePicker";
import { selectionOf, TargetPicker, TypedCount, useTargetPreview, type JobTarget } from "../../components/JobTargets";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, EmptyState, ErrorState, InlineError, SelectField, Spinner, TextareaField } from "../../components/ui";
import { plural } from "../../lib/format";
import { ScriptDescription, SelfPatchingWarning, TimeoutField } from "./parts";
import { ScriptPicker } from "./ScriptPicker";
import {
  cannotRunReason,
  formatSeconds,
  LIMITS,
  parseArgs,
  PLATFORM_NAMES,
  pwshWarning,
  scriptCovers,
  SHELL_PLATFORM,
  utf8Length,
  WAIT_OPTIONS,
} from "./scriptText";

const FIELDS = ["scriptId", "deviceIds", "args", "timeoutSeconds", "waitHours", "confirmCount"];

export interface RunPreset {
  deviceIds?: string[];
  args?: string[];
  timeoutSeconds?: number;
  /** The script's hash when the preset's job ran, to say when it has changed since. */
  sha256?: string;
}

/**
 * Starts a job. From a script page the script is fixed and devices are chosen; from a device page the device is fixed
 * and a script is chosen. A preset fills it in again from an earlier job.
 */
export function RunScriptDialog({ open, onClose, script, device, target, preset, onStarted }: {
  open: boolean;
  onClose: () => void;
  script?: Script;
  device?: Device;
  /** An organization, a site or a device group to run on (from the tree's menu): what it resolves to is shown, and the number typed. */
  target?: Extract<JobTarget, { id: string }>;
  preset?: RunPreset;
  /** Told of the job instead of the dialog's own ending (a toast, and the job's page): the caller shows what comes next. */
  onStarted?: (job: Job) => void;
}) {
  // The dialog mounts its body only while open, so each opening starts a fresh form.
  return (
    <Dialog
      open={open}
      onClose={onClose}
      size="lg"
      title={script ? `Run ${script.name}` : "Run a script"}
      description={device ? `On ${device.name}.` : target ? `On every device of ${target.label} that can run it.` : "Choose the devices to run it on."}
    >
      <RunForm onClose={onClose} script={script} device={device} target={target} preset={preset} onStarted={onStarted} />
    </Dialog>
  );
}

function RunForm({ onClose, script: fixedScript, device, target, preset, onStarted }: {
  onClose: () => void;
  script?: Script;
  device?: Device;
  target?: Extract<JobTarget, { id: string }>;
  preset?: RunPreset;
  onStarted?: (job: Job) => void;
}) {
  const navigate = useNavigate();
  const toast = useToast();
  const formId = useId();
  const scripts = useList<Script>(fixedScript ? null : "/scripts", device ? { deviceId: device.id } : undefined);
  const runnable = scripts.items.filter((s) => s.canRun);
  const [scriptId, setScriptId] = useState(fixedScript?.id ?? "");
  const script = fixedScript ?? runnable.find((s) => s.id === scriptId);

  const [deviceIds, setDeviceIds] = useState<Set<string>>(() => new Set(device ? [device.id] : (preset?.deviceIds ?? [])));
  const [argsText, setArgsText] = useState(() => (preset?.args ?? []).join("\n"));
  const [timeoutSeconds, setTimeoutSeconds] = useState(preset?.timeoutSeconds ?? fixedScript?.timeoutSeconds ?? 0);
  const [waitHours, setWaitHours] = useState(24);
  const [typed, setTyped] = useState("");
  const preview = useTargetPreview(true, target ?? { kind: "devices", devices: [] }, target && script ? { purpose: "script", scriptId: script.id } : null);
  const [problems, setProblems] = useState<Record<string, string>>({});

  const run = useApiMutation((input: JobInput) => api.post<Job>("/jobs", input), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: (job) => {
      onClose();
      if (onStarted) return onStarted(job);
      toast.success(`Started ${job.scriptName} on ${plural(job.total, "device")}.`);
      navigate(`/jobs/${job.id}`);
    },
  });

  const args = parseArgs(argsText);
  const err = (field: string) => problems[field] ?? fieldError(run.error, field);
  /** A field's own complaint goes once it is edited. */
  const edited = (field: string) =>
    setProblems((p) => {
      if (!(field in p)) return p;
      const { [field]: _gone, ...rest } = p;
      return rest;
    });

  function submit(e: FormEvent) {
    e.preventDefault();
    const p: Record<string, string> = {};
    if (!script) p.scriptId = "Choose a script.";
    if (target) {
      if (preview.willRun === 0 || typed.trim() !== String(preview.willRun)) p.confirmCount = `Type ${preview.willRun}, the number of devices that will run it.`;
    } else if (deviceIds.size === 0) p.deviceIds = "Choose at least one device.";
    if (!target && deviceIds.size > LIMITS.devices) p.deviceIds = `Choose at most ${LIMITS.devices} devices for one job.`;
    if (args.length > LIMITS.args) p.args = `Use at most ${LIMITS.args} arguments.`;
    const long = args.findIndex((a) => utf8Length(a) > LIMITS.argBytes);
    if (long >= 0) p.args = `Argument ${long + 1} is longer than 1 KiB.`;
    if (timeoutSeconds < LIMITS.minTimeout || timeoutSeconds > LIMITS.maxTimeout) p.timeoutSeconds = "Use a timeout from 1 second to 4 hours.";
    setProblems(p);
    if (Object.keys(p).length > 0 || !script) return;
    run.mutate(
      target
        ? { scriptId: script.id, deviceIds: [], selection: selectionOf(target) as NonNullable<JobInput["selection"]>, confirmCount: preview.willRun, args, timeoutSeconds, waitHours }
        : { scriptId: script.id, deviceIds: [...deviceIds], args, timeoutSeconds, waitHours },
      {
        onError: (e) => {
          // The selection changed meanwhile: show the new counts and ask again.
          if (e instanceof ApiError && e.code === "selection_changed") {
            setTyped("");
            preview.reload();
          }
        },
      },
    );
  }

  const changed = preset?.sha256 && script && preset.sha256 !== script.sha256;

  return (
    <form id={formId} onSubmit={submit} noValidate className="flex flex-col gap-3.5">
      {changed && (
        <Alert tone="info" title="The script has changed since that job">
          This runs the library&rsquo;s current version.
        </Alert>
      )}
      {!fixedScript &&
        (scripts.isPending ? (
          <Spinner label="Loading scripts…" className="py-4" />
        ) : scripts.isError ? (
          <ErrorState error={scripts.error} onRetry={() => void scripts.refetch()} compact />
        ) : runnable.length === 0 ? (
          <EmptyState title="No scripts can run here" compact>
            {target ? "The library has no script you may run." : "The library has no script you may run on this device."}{" "}
            <Link to="/scripts" className="text-accent hover:underline">
              Open the library
            </Link>
          </EmptyState>
        ) : (
          <ScriptPicker
            scripts={runnable}
            value={scriptId}
            required
            error={err("scriptId")}
            onChange={(id) => {
              edited("scriptId");
              setScriptId(id);
              setTimeoutSeconds(runnable.find((s) => s.id === id)?.timeoutSeconds ?? 0);
            }}
          />
        ))}
      {/* What it does and the arguments it takes, as written: the arguments are typed just below. The picker says it of the script chosen in it. */}
      {fixedScript && <ScriptDescription text={fixedScript.description} className="text-muted" />}
      {script && <SelfPatchingWarning key={script.id} shell={script.shell} body={script.body} scriptId={script.id} />}

      {target && script && <TargetPicker targets={[target]} which={0} onWhich={() => {}} state={preview} />}

      {fixedScript && !device && !target && <ScriptDevicePicker
          script={fixedScript}
          selected={deviceIds}
          onChange={(next) => {
            setDeviceIds(next);
            edited("deviceIds");
          }}
          error={err("deviceIds")}
        />}
      {device && err("deviceIds") && <p className="text-xs text-danger">{err("deviceIds")}</p>}
      {device && script && <DeviceWarning script={script} device={device} />}

      {script && (
        <>
          <TextareaField
            label="Arguments"
            value={argsText}
            onChange={(e) => {
              setArgsText(e.target.value);
              edited("args");
            }}
            error={err("args")}
            rows={3}
            spellCheck={false}
            autoCapitalize="off"
            className="[&_textarea]:font-mono [&_textarea]:text-xs"
            hint="One per line, passed exactly as typed. Arguments are kept with the job, and people who may see job arguments can read them, each read recorded. Never use them for passwords."
          />
          <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
            <TimeoutField
              key={script.id}
              label="Timeout"
              value={timeoutSeconds || script.timeoutSeconds}
              onChange={(v) => {
                setTimeoutSeconds(v);
                edited("timeoutSeconds");
              }}
              error={err("timeoutSeconds")}
              hint={`The script's default is ${formatSeconds(script.timeoutSeconds)}.`}
            />
            <SelectField
              label="Wait for offline devices"
              value={String(waitHours)}
              onChange={(e) => setWaitHours(Number(e.target.value))}
              error={err("waitHours")}
              hint="A device that does not come online in time is marked expired."
            >
              {WAIT_OPTIONS.map(([h, label]) => (
                <option key={h} value={h}>
                  {label}
                </option>
              ))}
            </SelectField>
          </div>
        </>
      )}

      {target && script && (
        <>
          <TypedCount
            willRun={preview.willRun}
            value={typed}
            onChange={(v) => {
              setTyped(v);
              edited("confirmCount");
            }}
            disabled={preview.reading}
          />
          {err("confirmCount") && <p className="text-xs text-danger">{err("confirmCount")}</p>}
        </>
      )}
      <InlineError error={run.error} fields={FIELDS} />
      <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line pt-3">
        {fixedScript && !device && !target && <span className="mr-auto text-sm text-muted tabular-nums">{plural(deviceIds.size, "device")} selected</span>}
        <Button onClick={onClose} disabled={run.isPending}>
          Cancel
        </Button>
        <Button type="submit" variant="primary" loading={run.isPending} icon={<Play className="size-4" aria-hidden />} disabled={!script}>
          {device ? "Run" : target ? (preview.willRun > 0 ? `Run on ${plural(preview.willRun, "device")}` : "Run") : deviceIds.size > 0 ? `Run on ${plural(deviceIds.size, "device")}` : "Run"}
        </Button>
      </div>
    </form>
  );
}

/** Running on one device: what happens there to a PowerShell 7 script, from its last inventory. */
function DeviceWarning({ script, device }: { script: Script; device: Device }) {
  const text = pwshWarning(script, [device]);
  return text ? <p className="text-xs text-warn">{text}</p> : null;
}

/** The devices a script can run on, to choose from. */
function ScriptDevicePicker({ script, selected, onChange, error }: {
  script: Script;
  selected: Set<string>;
  onChange: (next: Set<string>) => void;
  error: string | null;
}) {
  const classify = useCallback((d: Device) => (scriptCovers(script, d) ? cannotRunReason(d, script.shell) === null : null), [script]);
  return (
    <DevicePicker
      classify={classify}
      selected={selected}
      onChange={onChange}
      error={error}
      empty={{
        title: "No devices can run this script",
        body: `It runs on ${PLATFORM_NAMES[SHELL_PLATFORM[script.shell]]} devices with the EasyRMM agent${
          script.level === "shared" ? "" : ` in ${script.level === "site" ? "its site" : "its organization"}`
        }, where your role runs scripts.`,
      }}
      excluded={(n) => {
        const o = otherDevices(n);
        const agent = script.shell === "pwsh" ? "an agent that cannot run PowerShell 7 scripts yet" : "no EasyRMM agent";
        return `${o.devices} where it could run ${o.is} not listed: ${agent}, not ${PLATFORM_NAMES[SHELL_PLATFORM[script.shell]]}, or your role does not run scripts there.`;
      }}
      note={(chosen) => pwshWarning(script, chosen)}
    />
  );
}
