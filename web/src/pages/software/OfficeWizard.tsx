import { useCallback, useId, useMemo, useState, type FormEvent, type ReactNode } from "react";
import { useNavigate } from "react-router";
import { useQuery } from "@tanstack/react-query";
import { ArrowLeft, ArrowRight, FileDown, X } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Device, Job, OfficeDeviceVerdict, OfficeFamily, OfficeOptions, OfficeRemoveOld, OfficeSoftwareInput } from "../../api/types";
import { DevicePicker } from "../../components/DevicePicker";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, cx, ErrorState, Field, InlineError, Input, KeyValueList, SelectField, Spinner, TextField } from "../../components/ui";
import { plural } from "../../lib/format";
import { TimeoutField } from "../scripts/parts";
import { formatSeconds, LIMITS, WAIT_OPTIONS } from "../scripts/scriptText";
import {
  buildLabel,
  buildRequest,
  defaultChoices,
  kmsHostProblem,
  kmsPortProblem,
  OFFICE_GROUP_ADVICE,
  OFFICE_STEPS,
  OFFICE_TIMEOUT,
  productIds,
  productNames,
  productsOf,
  type OfficeChoices,
  type OfficeStepId,
} from "./softwareOfficeText";

/**
 * The Install Office button and its wizard: one entry wherever software is
 * installed (ADR-0105). From a device page the computer is fixed; elsewhere
 * computers are chosen in the first step.
 */
export function InstallOfficeButton({ device, variant = "secondary" }: { device?: Device; variant?: "primary" | "secondary" }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <Button variant={variant} icon={<FileDown className="size-4" aria-hidden />} onClick={() => setOpen(true)}>
        Install Office
      </Button>
      <OfficeWizard open={open} onClose={() => setOpen(false)} device={device} />
    </>
  );
}

export function OfficeWizard({ open, onClose, device }: { open: boolean; onClose: () => void; device?: Device }) {
  return (
    <Dialog open={open} onClose={onClose} size="lg" title="Install Microsoft Office" description={device ? `On ${device.name}. Each computer downloads Office from Microsoft.` : "Each computer downloads Office from Microsoft."}>
      <WizardBody onClose={onClose} device={device} />
    </Dialog>
  );
}

function WizardBody({ onClose, device }: { onClose: () => void; device?: Device }) {
  const options = useApi<OfficeOptions>("/software/office/options", undefined, { staleTime: 60_000 });
  if (options.isPending) return <Spinner label="Loading Office versions…" className="p-8" />;
  if (options.isError) return <div className="p-5"><ErrorState error={options.error} onRetry={() => void options.refetch()} compact /></div>;
  return <Wizard options={options.data} onClose={onClose} device={device} />;
}

const ORDER: OfficeStepId[] = OFFICE_STEPS.map((s) => s.id);

function Wizard({ options, onClose, device }: { options: OfficeOptions; onClose: () => void; device?: Device }) {
  const navigate = useNavigate();
  const toast = useToast();
  const [step, setStep] = useState<OfficeStepId>("edition");
  const [reached, setReached] = useState(0);
  const [c, setC] = useState<OfficeChoices>(() => defaultChoices(options));
  const [deviceIds, setDeviceIds] = useState<Set<string>>(() => new Set(device ? [device.id] : []));
  const [accept, setAccept] = useState(false);
  const [timeoutSeconds, setTimeoutSeconds] = useState(OFFICE_TIMEOUT);
  const [waitHours, setWaitHours] = useState(24);
  const [problems, setProblems] = useState<Record<string, string>>({});

  const family = options.families.find((f) => f.id === c.family);
  const volume = family?.licensing === "volume";
  const index = ORDER.indexOf(step);
  const set = (patch: Partial<OfficeChoices>) => {
    setC((prev) => ({ ...prev, ...patch }));
    setProblems({});
  };

  const body = useMemo<OfficeSoftwareInput>(
    () => ({
      deviceIds: [...deviceIds],
      manager: "office",
      action: "install",
      package: c.suite,
      office: buildRequest(c, options, true),
      timeoutSeconds,
      waitHours,
    }),
    [c, options, deviceIds, timeoutSeconds, waitHours],
  );

  const start = useApiMutation((input: OfficeSoftwareInput) => api.post<Job>("/jobs/software", input), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: (job) => {
      toast.success(`Started ${job.scriptName} on ${plural(job.total, "device")}.`);
      onClose();
      navigate(`/jobs/${job.id}`);
    },
  });

  // The review asks the server, per computer, before anything is sent (a dry run of the same rules).
  const checkBody = JSON.stringify({ ...body, timeoutSeconds: undefined, waitHours: undefined });
  const verdicts = useQuery({
    queryKey: ["office-check", checkBody],
    queryFn: () => api.post<{ devices: OfficeDeviceVerdict[] }>("/jobs/software/office-check", JSON.parse(checkBody)),
    enabled: step === "review" && deviceIds.size > 0,
    gcTime: 0,
    retry: false,
    refetchOnWindowFocus: false,
  });
  const refused = (verdicts.data?.devices ?? []).filter((v) => !v.allowed);

  function validate(id: OfficeStepId): Record<string, string> {
    const p: Record<string, string> = {};
    if (id === "edition") {
      if (deviceIds.size === 0) p.deviceIds = "Choose at least one computer.";
      if (deviceIds.size > LIMITS.devices) p.deviceIds = `Choose at most ${LIMITS.devices} computers for one job.`;
    }
    if (id === "setup") {
      if (c.languages.length === 0) p.languages = "Choose at least one language.";
      if (c.languages.length > options.maxLanguages) p.languages = `Choose at most ${options.maxLanguages} languages.`;
      if ((c.visio || c.project) && c.languages.some((l) => options.languages.find((x) => x.id === l)?.noAddon)) {
        p.languages = "One of the languages is not available in Visio or Project. Remove it, or leave Visio and Project out.";
      }
    }
    if (id === "activation" && volume && c.kmsCustom) {
      const h = kmsHostProblem(c.kmsHost);
      if (h) p.kmsHost = h;
      else if (c.kmsHost.trim() === "") p.kmsHost = "Type the KMS host, or choose to find it automatically.";
      const q = kmsPortProblem(c.kmsPort);
      if (q) p.kmsPort = q;
    }
    if (id === "review") {
      if (!accept) p.accept = "Accept Microsoft's licence terms to install.";
      if (timeoutSeconds < LIMITS.minTimeout || timeoutSeconds > LIMITS.maxTimeout) p.timeoutSeconds = "Use a timeout from 1 second to 4 hours.";
    }
    return p;
  }

  function go(to: number) {
    setStep(ORDER[to] ?? "edition");
    setReached((r) => Math.max(r, to));
    setProblems({});
  }

  function submit(e: FormEvent) {
    e.preventDefault();
    const p = validate(step);
    setProblems(p);
    if (Object.keys(p).length > 0) return;
    if (step !== "review") {
      go(index + 1);
      return;
    }
    if (verdicts.isPending || verdicts.isError || refused.length > 0) return;
    start.mutate({ ...body, office: buildRequest(c, options, accept) });
  }

  function jump(to: number) {
    // Forward only through steps that pass; back is always allowed.
    for (let i = index; i < to; i++) {
      const p = validate(ORDER[i] as OfficeStepId);
      if (Object.keys(p).length > 0) {
        setStep(ORDER[i] as OfficeStepId);
        setProblems(p);
        return;
      }
    }
    go(to);
  }

  const err = (field: string) => problems[field] ?? fieldError(start.error, field);
  const classify = useCallback((d: Device) => (d.platform === "windows" ? d.canManageSoftware : null), []);
  const current = OFFICE_STEPS[index];

  return (
    <form onSubmit={submit} noValidate className="flex min-h-0 flex-col">
      <div className="min-h-0 flex-1 overflow-y-auto px-5 py-4">
        <Stepper index={index} reached={reached} onJump={jump} />
        <h3 className="mt-3 text-sm font-semibold">{current?.title}</h3>
        <div className="mt-3 flex flex-col gap-4">
          {step === "edition" && <EditionStep options={options} c={c} set={set} setFamily={(f) => setC((prev) => defaultChoices(options, f, prev))} />}
          {step === "edition" && !device && (
            <DevicePicker
              classify={classify}
              selected={deviceIds}
              onChange={(next) => {
                setDeviceIds(next);
                setProblems({});
              }}
              error={err("deviceIds") ?? null}
              empty={{ title: "No Windows computers to choose from", body: "Office runs on Windows computers with the EasyRMM agent, where your role manages software." }}
              excluded={(n) => `${plural(n, "computer")} not listed: not Windows, no EasyRMM agent, or your role does not manage software there.`}
            />
          )}
          {step === "setup" && <SetupStep options={options} c={c} set={set} error={err("languages")} />}
          {step === "activation" && <ActivationStep options={options} c={c} set={set} volume={volume} errors={{ host: err("kmsHost"), port: err("kmsPort") }} />}
          {step === "remove" && <RemoveStep options={options} c={c} set={set} />}
          {step === "review" && (
            <ReviewStep
              options={options}
              c={c}
              device={device}
              deviceCount={deviceIds.size}
              verdicts={verdicts}
              refused={refused}
              onDrop={(ids) => {
                const next = new Set(deviceIds);
                for (const id of ids) next.delete(id);
                setDeviceIds(next);
              }}
              accept={accept}
              onAccept={(v) => {
                setAccept(v);
                setProblems({});
              }}
              acceptError={err("accept")}
              timeoutSeconds={timeoutSeconds}
              onTimeout={setTimeoutSeconds}
              timeoutError={err("timeoutSeconds")}
              waitHours={waitHours}
              onWait={setWaitHours}
            />
          )}
          <InlineError error={start.error} fields={["deviceIds", "action", "manager", "package", "timeoutSeconds", "waitHours", "office.accept"]} />
          {start.error ? <ServerFieldErrors error={start.error} /> : null}
        </div>
      </div>
      <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line px-5 py-3">
        {!device && <span className="mr-auto text-sm text-muted tabular-nums">{plural(deviceIds.size, "computer")} selected</span>}
        <Button type="button" onClick={onClose} disabled={start.isPending}>
          Cancel
        </Button>
        {index > 0 && (
          <Button type="button" icon={<ArrowLeft className="size-4" aria-hidden />} onClick={() => go(index - 1)} disabled={start.isPending}>
            Back
          </Button>
        )}
        {step !== "review" ? (
          <Button type="submit" variant="primary" icon={<ArrowRight className="size-4" aria-hidden />}>
            Next
          </Button>
        ) : (
          <Button type="submit" variant="primary" loading={start.isPending} disabled={verdicts.isPending || verdicts.isError || refused.length > 0 || deviceIds.size === 0} icon={<FileDown className="size-4" aria-hidden />}>
            {deviceIds.size > 0 && !device ? `Install on ${plural(deviceIds.size, "computer")}` : "Install Office"}
          </Button>
        )}
      </div>
    </form>
  );
}

/** Server complaints about the Office choices (office.*), which no single field in the form owns. */
function ServerFieldErrors({ error }: { error: unknown }) {
  const e = error as { fields?: Record<string, string> } | null;
  const entries = Object.entries(e?.fields ?? {}).filter(([k]) => k.startsWith("office."));
  if (entries.length === 0) return null;
  return (
    <Alert tone="danger" title="The server did not accept these choices">
      <ul className="list-disc pl-5">
        {entries.map(([k, v]) => (
          <li key={k}>{v}</li>
        ))}
      </ul>
    </Alert>
  );
}

function Stepper({ index, reached, onJump }: { index: number; reached: number; onJump: (to: number) => void }) {
  return (
    <nav aria-label="Steps">
      <ol className="flex flex-wrap items-center gap-x-1 gap-y-1 text-xs">
        {OFFICE_STEPS.map((s, i) => {
          const here = i === index;
          const can = i <= reached || i === index + 1;
          return (
            <li key={s.id} className="flex items-center gap-1">
              <button
                type="button"
                aria-current={here ? "step" : undefined}
                disabled={!can}
                onClick={() => onJump(i)}
                className={cx(
                  "flex items-center gap-1.5 rounded-md px-1.5 py-1 font-medium",
                  here ? "bg-accent-soft text-fg" : "text-muted hover:text-fg disabled:opacity-60 disabled:hover:text-muted",
                )}
              >
                <span className={cx("grid size-5 place-items-center rounded-full border text-[11px] tabular-nums", here ? "border-accent bg-accent text-accent-fg" : "border-line")}>{i + 1}</span>
                <span className={here ? undefined : "hidden sm:inline"}>{s.label}</span>
              </button>
              {i < OFFICE_STEPS.length - 1 && <span aria-hidden className="hidden text-faint sm:inline">/</span>}
            </li>
          );
        })}
      </ol>
      <p className="sr-only" aria-live="polite">{`Step ${index + 1} of ${OFFICE_STEPS.length}: ${OFFICE_STEPS[index]?.title ?? ""}`}</p>
    </nav>
  );
}

/** A radio or checkbox with a title and a line under it, as one tappable box. */
function Choice({ type = "radio", name, checked, onChange, title, children, disabled }: {
  type?: "radio" | "checkbox";
  name?: string;
  checked: boolean;
  onChange: (checked: boolean) => void;
  title: ReactNode;
  children?: ReactNode;
  disabled?: boolean;
}) {
  return (
    <label className={cx("flex cursor-pointer items-start gap-2.5 rounded-lg border p-3 text-sm", checked ? "border-accent bg-accent-soft" : "border-line bg-surface hover:bg-raised", disabled && "cursor-not-allowed opacity-60")}>
      <input type={type} name={name} checked={checked} disabled={disabled} onChange={(e) => onChange(e.target.checked)} className="mt-0.5 size-4 shrink-0 accent-accent" />
      <span className="min-w-0">
        <span className="block font-medium">{title}</span>
        {children && <span className="mt-0.5 block text-xs text-muted">{children}</span>}
      </span>
    </label>
  );
}

type SetChoices = (patch: Partial<OfficeChoices>) => void;

function EditionStep({ options, c, set, setFamily }: { options: OfficeOptions; c: OfficeChoices; set: SetChoices; setFamily: (f: OfficeFamily) => void }) {
  const family = options.families.find((f) => f.id === c.family);
  const suites = productsOf(options, c.family, "suite");
  const visios = productsOf(options, c.family, "visio");
  const projects = productsOf(options, c.family, "project");
  const channels = options.channels.filter((ch) => ch.families.includes(c.family));
  const channel = channels.find((ch) => ch.id === c.channel);
  const builds = channel?.builds ?? [];
  return (
    <>
      <fieldset>
        <legend className="mb-1.5 text-xs font-medium text-muted">Edition</legend>
        <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
          {options.families.map((f) => (
            <Choice key={f.id} name="office-family" checked={c.family === f.id} onChange={() => setFamily(f.id)} title={f.name}>
              {f.description}
            </Choice>
          ))}
        </div>
      </fieldset>

      {suites.length > 1 && (
        <fieldset>
          <legend className="mb-1.5 text-xs font-medium text-muted">{c.family === "m365" ? "Plan" : "Suite"}</legend>
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
            {suites.map((p) => (
              <Choice key={p.id} name="office-suite" checked={c.suite === p.id} onChange={() => set({ suite: p.id })} title={p.name} />
            ))}
          </div>
        </fieldset>
      )}

      {(visios.length > 0 || projects.length > 0) && (
        <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
          {visios.length > 0 && (
            <SelectField label="Visio" value={c.visio} onChange={(e) => set({ visio: e.target.value })}>
              <option value="">Not included</option>
              {visios.map((p) => (
                <option key={p.id} value={p.id}>
                  {p.name}
                </option>
              ))}
            </SelectField>
          )}
          {projects.length > 0 && (
            <SelectField label="Project" value={c.project} onChange={(e) => set({ project: e.target.value })}>
              <option value="">Not included</option>
              {projects.map((p) => (
                <option key={p.id} value={p.id}>
                  {p.name}
                </option>
              ))}
            </SelectField>
          )}
        </div>
      )}

      {family?.eea && (
        <Choice type="checkbox" checked={c.eea} onChange={(v) => set({ eea: v })} title="My organization is in the EEA or Switzerland (no Teams)">
          Microsoft uses different product IDs there. Turn this on if the Microsoft 365 plan is without Teams.
        </Choice>
      )}

      <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
        {c.family === "m365" ? (
          <SelectField label="Update channel" value={c.channel} onChange={(e) => set({ channel: e.target.value, version: "" })} hint={channel?.description}>
            {channels.map((ch) => (
              <option key={ch.id} value={ch.id}>
                {ch.name}
              </option>
            ))}
          </SelectField>
        ) : (
          <Field label="Update channel" hint={channel?.description}>
            <p className="rounded-md border border-line bg-raised px-3 py-2 text-sm">{channel?.name ?? c.channel}</p>
          </Field>
        )}
        <SelectField
          label="Version"
          value={c.version}
          onChange={(e) => set({ version: e.target.value })}
          disabled={builds.length === 0}
          hint={builds.length === 0 ? "The list of builds is not available; the newest build is installed." : "Newest, or pin a build."}
        >
          <option value="">Newest</option>
          {builds.map((b) => (
            <option key={b.version} value={b.version}>
              {buildLabel(b)}
            </option>
          ))}
        </SelectField>
      </div>
    </>
  );
}

function SetupStep({ options, c, set, error }: { options: OfficeOptions; c: OfficeChoices; set: SetChoices; error?: string | null }) {
  const [query, setQuery] = useState("");
  const searchId = useId();
  const apps = options.excludeApps.find((x) => x.family === c.family)?.apps ?? [];
  const addon = c.visio !== "" || c.project !== "";
  const q = query.trim().toLowerCase();
  const shown = options.languages.filter((l) => q === "" || l.name.toLowerCase().includes(q) || l.id.includes(q));
  const name = (id: string) => options.languages.find((l) => l.id === id)?.name ?? id;
  const toggle = (id: string, on: boolean) => set({ languages: on ? [...c.languages, id] : c.languages.filter((x) => x !== id) });
  return (
    <>
      <fieldset>
        <legend className="mb-1.5 text-xs font-medium text-muted">Architecture</legend>
        <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
          <Choice name="office-arch" checked={c.edition === "64"} onChange={() => set({ edition: "64" })} title="64-bit">
            Recommended.
          </Choice>
          <Choice name="office-arch" checked={c.edition === "32"} onChange={() => set({ edition: "32" })} title="32-bit">
            Only when an add-in needs it. A computer with 32-bit Windows gets this.
          </Choice>
        </div>
      </fieldset>

      <fieldset>
        <legend className="mb-1.5 text-xs font-medium text-muted">Languages</legend>
        <div className="flex flex-col gap-2">
          {c.languages.length > 0 && (
            <ul className="flex flex-wrap gap-1.5" aria-label="Chosen languages">
              {c.languages.map((id, i) => (
                <li key={id} className="flex items-center gap-1 rounded-md border border-line bg-raised py-0.5 pl-2 pr-0.5 text-xs">
                  <span>{name(id)}</span>
                  {i === 0 ? (
                    <Badge tone="accent">Display language</Badge>
                  ) : (
                    <button type="button" className="rounded px-1 text-accent hover:underline" onClick={() => set({ languages: [id, ...c.languages.filter((x) => x !== id)] })}>
                      Make first
                    </button>
                  )}
                  <button type="button" aria-label={`Remove ${name(id)}`} className="grid size-5 place-items-center rounded text-muted hover:text-fg" onClick={() => toggle(id, false)}>
                    <X className="size-3.5" aria-hidden />
                  </button>
                </li>
              ))}
            </ul>
          )}
          <label htmlFor={searchId} className="sr-only">
            Find a language
          </label>
          <Input
            id={searchId}
            type="search"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") e.preventDefault();
            }}
            placeholder="Find a language"
            autoComplete="off"
          />
          <div className="max-h-48 overflow-y-auto rounded-lg border border-line bg-surface p-1">
            {shown.length === 0 && <p className="p-2 text-sm text-muted">No language matches “{query}”.</p>}
            {shown.map((l) => {
              const on = c.languages.includes(l.id);
              const blocked = addon && l.noAddon === true && !on;
              return (
                <label key={l.id} className={cx("flex items-center gap-2 rounded px-2 py-1 text-sm", blocked ? "opacity-60" : "cursor-pointer hover:bg-raised")}>
                  <input type="checkbox" className="size-4 accent-accent" checked={on} disabled={blocked || (!on && c.languages.length >= options.maxLanguages)} onChange={(e) => toggle(l.id, e.target.checked)} />
                  <span>{l.name}</span>
                  {blocked && <span className="text-xs text-muted">not in Visio or Project</span>}
                </label>
              );
            })}
          </div>
          <p className="text-xs text-muted">The first language is the display language. Up to {options.maxLanguages}.</p>
          {error && <p className="text-xs text-danger" role="alert">{error}</p>}
        </div>
      </fieldset>

      {apps.length > 0 && (
        <fieldset>
          <legend className="mb-1.5 text-xs font-medium text-muted">Leave out these apps</legend>
          <div className="grid grid-cols-1 gap-x-4 gap-y-1.5 sm:grid-cols-3">
            {apps.map((a) => (
              <label key={a.id} className="flex items-center gap-2 text-sm">
                <input
                  type="checkbox"
                  className="size-4 accent-accent"
                  checked={c.excludeApps.includes(a.id)}
                  onChange={(e) => set({ excludeApps: e.target.checked ? [...c.excludeApps, a.id] : c.excludeApps.filter((x) => x !== a.id) })}
                />
                {a.name}
              </label>
            ))}
          </div>
        </fieldset>
      )}
    </>
  );
}

function ActivationStep({ options, c, set, volume, errors }: { options: OfficeOptions; c: OfficeChoices; set: SetChoices; volume: boolean; errors: { host?: string | null; port?: string | null } }) {
  if (!volume) {
    return (
      <>
        <p className="text-sm">Users sign in with their Microsoft 365 account. There is nothing to enter here.</p>
        <Choice type="checkbox" checked={c.shared} onChange={(v) => set({ shared: v })} title="Shared computer activation">
          For remote desktop or virtual desktop hosts where many people sign in to one computer.
        </Choice>
      </>
    );
  }
  return (
    <>
      <p className="text-sm text-muted">Office LTSC is a volume licence. It activates against a Key Management Service (KMS) host.</p>
      <fieldset>
        <legend className="mb-1.5 text-xs font-medium text-muted">KMS host</legend>
        <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
          <Choice name="office-kms" checked={!c.kmsCustom} onChange={() => set({ kmsCustom: false })} title="Find it automatically">
            Each computer looks for the KMS host through DNS, or uses Active Directory activation.
          </Choice>
          <Choice name="office-kms" checked={c.kmsCustom} onChange={() => set({ kmsCustom: true })} title="Use this KMS host">
            Set the host and port on each computer.
          </Choice>
        </div>
      </fieldset>
      {c.kmsCustom && (
        <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-3">
          <TextField
            label="KMS host"
            value={c.kmsHost}
            onChange={(e) => set({ kmsHost: e.target.value })}
            error={errors.host}
            placeholder="kms.example.com"
            spellCheck={false}
            autoCapitalize="off"
            autoComplete="off"
            className="sm:col-span-2"
            hint="A host name or IPv4 address."
          />
          <TextField
            label="Port"
            value={c.kmsPort}
            onChange={(e) => set({ kmsPort: e.target.value })}
            error={errors.port}
            inputMode="numeric"
            placeholder={String(options.defaultKmsPort)}
            autoComplete="off"
            hint={`Empty is ${options.defaultKmsPort}.`}
          />
        </div>
      )}
      <p className="text-xs text-muted">KMS needs at least 5 computers with Office to activate. Nothing secret is sent.</p>
    </>
  );
}

function RemoveStep({ options, c, set }: { options: OfficeOptions; c: OfficeChoices; set: SetChoices }) {
  return (
    <>
      <fieldset>
        <legend className="mb-1.5 text-xs font-medium text-muted">Remove older Office first</legend>
        <div className="grid grid-cols-1 gap-2 sm:grid-cols-2">
          {options.removeOld.map((r) => (
            <Choice key={r.id} name="office-remove" checked={c.removeOld === r.id} onChange={() => set({ removeOld: r.id as OfficeRemoveOld })} title={r.name}>
              {r.description}
            </Choice>
          ))}
        </div>
      </fieldset>
      <Choice type="checkbox" checked={c.closeApps} onChange={(v) => set({ closeApps: v })} title="Close open Office apps (unsaved work is lost)">
        Without this, a computer with Word, Excel or Outlook open is refused and nothing changes.
      </Choice>
    </>
  );
}

const REMOVE_WORDS: Record<OfficeRemoveOld, string> = {
  none: "Other Office versions stay.",
  msi: "Old Office installed with Windows Installer (2016 and older) is removed first.",
  c2r: "The Click-to-Run Office that is installed is removed first.",
  both: "Old Windows Installer Office and the installed Click-to-Run Office are removed first.",
};

function ReviewStep({ options, c, device, deviceCount, verdicts, refused, onDrop, accept, onAccept, acceptError, timeoutSeconds, onTimeout, timeoutError, waitHours, onWait }: {
  options: OfficeOptions;
  c: OfficeChoices;
  device?: Device;
  deviceCount: number;
  verdicts: { isPending: boolean; isError: boolean; error: unknown; data?: { devices: OfficeDeviceVerdict[] }; refetch: () => unknown };
  refused: OfficeDeviceVerdict[];
  onDrop: (ids: string[]) => void;
  accept: boolean;
  onAccept: (v: boolean) => void;
  acceptError?: string | null;
  timeoutSeconds: number;
  onTimeout: (v: number) => void;
  timeoutError?: string | null;
  waitHours: number;
  onWait: (v: number) => void;
}) {
  const family = options.families.find((f) => f.id === c.family);
  const channel = options.channels.find((ch) => ch.id === c.channel);
  const langName = (id: string) => options.languages.find((l) => l.id === id)?.name ?? id;
  const appName = (id: string) => options.excludeApps.flatMap((x) => x.apps).find((a) => a.id === id)?.name ?? id;
  const activation = !family
    ? ""
    : family.licensing === "volume"
      ? c.kmsCustom
        ? `KMS host ${c.kmsHost.trim()}, port ${c.kmsPort.trim() || options.defaultKmsPort}`
        : "KMS, host found through DNS"
      : c.shared
        ? "Users sign in; shared computer activation"
        : "Users sign in";
  const items: [ReactNode, ReactNode][] = [
    ["Office", productNames(c, options)],
    ["Channel", channel?.name ?? c.channel],
    ["Version", c.version || "Newest"],
    ["Architecture", `${c.edition}-bit`],
    ["Languages", c.languages.map(langName).join(", ")],
    ["Left out", c.excludeApps.length > 0 ? c.excludeApps.map(appName).join(", ") : "Nothing"],
    ["Activation", activation],
    ["Older Office", REMOVE_WORDS[c.removeOld]],
    ["Open Office apps", c.closeApps ? "Closed; unsaved work is lost" : "A computer with Office open is refused"],
  ];
  if (c.eea) items.splice(1, 0, ["Product IDs", "EEA and Switzerland, no Teams"]);
  return (
    <>
      <KeyValueList items={items} />
      {productIds(c).length === 0 && <Alert tone="danger">Go back and choose an edition.</Alert>}

      <section aria-labelledby="office-computers">
        <h4 id="office-computers" className="mb-1.5 text-xs font-medium text-muted">
          {device ? "Computer" : `Computers (${deviceCount})`}
        </h4>
        {deviceCount === 0 ? (
          <Alert tone="danger">No computers are chosen. Go back to the first step.</Alert>
        ) : verdicts.isPending ? (
          <Spinner label="Checking each computer…" className="py-3" />
        ) : verdicts.isError ? (
          <ErrorState error={verdicts.error} onRetry={() => void verdicts.refetch()} compact />
        ) : (
          <ul className="divide-y divide-line rounded-lg border border-line">
            {(verdicts.data?.devices ?? []).map((v) => (
              <li key={v.deviceId} className="flex flex-wrap items-start gap-x-3 gap-y-1 px-3 py-2 text-sm">
                <span className="font-medium">{v.name}</span>
                {v.allowed ? <Badge tone={v.note ? "warn" : "ok"}>{v.note ? "Allowed, with a note" : "Can install"}</Badge> : <Badge tone="danger">Refused</Badge>}
                {(v.allowed ? v.note : v.reason) && <p className={cx("w-full text-xs", v.allowed ? "text-muted" : "text-danger")}>{v.allowed ? v.note : v.reason}</p>}
              </li>
            ))}
          </ul>
        )}
        {refused.length > 0 && (
          <div className="mt-2 flex flex-wrap items-center gap-2">
            <p className="text-sm text-danger" role="alert">
              {plural(refused.length, "computer")} cannot take this Office. A job runs only when every computer passes.
            </p>
            {!device && deviceCount > refused.length && (
              <Button type="button" onClick={() => onDrop(refused.map((v) => v.deviceId))}>
                Leave out {refused.length === 1 ? "that computer" : "those computers"}
              </Button>
            )}
          </div>
        )}
      </section>

      <Alert tone="info">
        Each computer downloads about 3 GB from Microsoft.
        {deviceCount > OFFICE_GROUP_ADVICE && " With this many computers, consider installing in groups of 10 or fewer to spread the traffic."}
      </Alert>

      <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
        <TimeoutField label="Timeout" value={timeoutSeconds} onChange={onTimeout} error={timeoutError} hint={`An Office install is slow; the default is ${formatSeconds(OFFICE_TIMEOUT)}.`} />
        <SelectField label="Wait for offline computers" value={String(waitHours)} onChange={(e) => onWait(Number(e.target.value))} hint="A computer that does not come online in time is marked expired.">
          {WAIT_OPTIONS.map(([h, label]) => (
            <option key={h} value={h}>
              {label}
            </option>
          ))}
        </SelectField>
      </div>

      <div>
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-0.5 size-4 shrink-0 accent-accent" checked={accept} onChange={(e) => onAccept(e.target.checked)} aria-invalid={acceptError ? true : undefined} />
          I accept Microsoft's licence terms for these computers.
        </label>
        {acceptError && <p className="mt-1 text-xs text-danger" role="alert">{acceptError}</p>}
      </div>
    </>
  );
}
