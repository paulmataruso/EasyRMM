import { useCallback, useId, useMemo, useState, type FormEvent, type ReactNode } from "react";
import { useNavigate } from "react-router";
import { useQuery } from "@tanstack/react-query";
import { ArrowLeft, ArrowRight, FileDown, X } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useList, useOrganizations, useSites } from "../../api/hooks";
import type { CatalogEntry, CatalogEntryInput, Device, DeviceGroup, Job, OfficeDeployment, OfficeDeploymentInput, OfficeDeviceVerdict, OfficeFamily, OfficeFilesSource, OfficeOptions, OfficeRemoveOld, OfficeSoftwareInput, SoftwarePolicyScope } from "../../api/types";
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
  buildSavedRequest,
  choicesFromRequest,
  defaultChoices,
  defaultPackageName,
  kmsHostProblem,
  kmsPortProblem,
  OFFICE_GROUP_ADVICE,
  officeSteps,
  OFFICE_TIMEOUT,
  packageNameProblem,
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

/** The wizard used for the software catalog: a new Office package, or an existing one to edit (ADR-0105 D9). */
export interface OfficeCatalogTarget {
  entry: CatalogEntry | null;
  /** The organization a new package starts in. */
  organizationId: string;
}

/** The wizard used for an Office deployment: a new one, or an existing one to edit. */
export interface OfficeDeploymentTarget {
  deployment: OfficeDeployment | null;
  /** The organization a new deployment starts in. */
  organizationId: string;
}

export function OfficeWizard({ open, onClose, device, catalog, deployment }: { open: boolean; onClose: () => void; device?: Device; catalog?: OfficeCatalogTarget; deployment?: OfficeDeploymentTarget }) {
  const title = deployment
    ? deployment.deployment
      ? `Edit ${deployment.deployment.name}`
      : "New Office deployment"
    : catalog
      ? catalog.entry
        ? `Edit ${catalog.entry.name}`
        : "Add Microsoft Office package"
      : "Install Microsoft Office";
  const description = deployment
    ? "Office for an organization, a site or a device group. Install it by hand, or have it installed on new computers when they check in. Closing open apps and removing older Office are never saved."
    : catalog
    ? "Saved choices a policy can install on many computers. Closing open apps and removing older Office are never saved."
    : device
      ? `On ${device.name}. Each computer downloads Office from Microsoft.`
      : "Each computer downloads Office from Microsoft.";
  return (
    <Dialog open={open} onClose={onClose} size="lg" title={title} description={description}>
      <WizardBody onClose={onClose} device={device} catalog={catalog} deployment={deployment} />
    </Dialog>
  );
}

function WizardBody({ onClose, device, catalog, deployment }: { onClose: () => void; device?: Device; catalog?: OfficeCatalogTarget; deployment?: OfficeDeploymentTarget }) {
  const options = useApi<OfficeOptions>("/software/office/options", undefined, { staleTime: 60_000 });
  if (options.isPending) return <Spinner label="Loading Office versions…" className="p-8" />;
  if (options.isError) return <div className="p-5"><ErrorState error={options.error} onRetry={() => void options.refetch()} compact /></div>;
  return <Wizard options={options.data} onClose={onClose} device={device} catalog={catalog} deployment={deployment} />;
}

function Wizard({ options, onClose, device, catalog: catalogTarget, deployment }: { options: OfficeOptions; onClose: () => void; device?: Device; catalog?: OfficeCatalogTarget; deployment?: OfficeDeploymentTarget }) {
  const navigate = useNavigate();
  const toast = useToast();
  // A deployment is saved like a catalog package: choices only, no computers to pick and nothing to remove.
  const catalog = catalogTarget ?? (deployment ? { entry: null, organizationId: deployment.organizationId } : undefined);
  const steps = officeSteps(!!catalog);
  const ORDER: OfficeStepId[] = steps.map((st) => st.id);
  const [step, setStep] = useState<OfficeStepId>("edition");
  const [reached, setReached] = useState(0);
  const [c, setC] = useState<OfficeChoices>(() => {
    const saved = deployment?.deployment?.config ?? catalog?.entry?.officeConfig;
    return saved ? choicesFromRequest(saved, options) : defaultChoices(options);
  });
  // The deployment's own settings: where it applies, where the files come from, and whether new computers get it.
  const dep = deployment?.deployment ?? null;
  const [depName, setDepName] = useState(dep?.name ?? "");
  const [depOrg, setDepOrg] = useState(dep?.organizationId ?? deployment?.organizationId ?? "");
  const [depScope, setDepScope] = useState<SoftwarePolicyScope>(dep?.scope ?? "org");
  const [depSite, setDepSite] = useState(dep?.siteId ?? "");
  const [depGroup, setDepGroup] = useState(dep?.groupId ?? "");
  const [depSource, setDepSource] = useState<OfficeFilesSource>(dep?.source ?? "microsoft");
  const [depAuto, setDepAuto] = useState(dep?.autoInstall ?? false);
  const [depAccept, setDepAccept] = useState(false);
  // Saving the choices as a catalog package: always in the catalog, optional when installing.
  const orgs = useOrganizations();
  const [saveIt, setSaveIt] = useState(false);
  const [pkgName, setPkgName] = useState(() => catalog?.entry?.name ?? "");
  const [pkgOrg, setPkgOrg] = useState(() => catalog?.entry?.organizationId ?? catalog?.organizationId ?? device?.organizationId ?? "");
  const [pkgAccept, setPkgAccept] = useState(false);
  const [saved, setSaved] = useState<CatalogEntry | null>(null);
  const [deviceIds, setDeviceIds] = useState<Set<string>>(() => new Set(device ? [device.id] : []));
  const [accept, setAccept] = useState(false);
  const [useUploaded, setUseUploaded] = useState(false);
  // The choice of the uploaded Office Deployment Tool is offered only when one is uploaded for a chosen computer's organization.
  const allDevices = useList<Device>("/devices");
  const allCatalog = useList<CatalogEntry>("/software/catalog");
  const odtOrgs = new Set(allCatalog.items.filter((e) => e.officeOdt && e.enabled).map((e) => e.organizationId));
  const chosenOrgs = allDevices.items.filter((d) => deviceIds.has(d.id)).map((d) => d.organizationId);
  const odtOffered = !catalog && chosenOrgs.some((o) => odtOrgs.has(o));
  const odtEverywhere = odtOffered && chosenOrgs.every((o) => odtOrgs.has(o));
  const odtForced = useUploaded && odtEverywhere;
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
      office: { ...buildRequest(c, options, true), ...(odtForced ? { odtSource: "uploaded" as const } : {}) },
      timeoutSeconds,
      waitHours,
    }),
    [c, options, deviceIds, timeoutSeconds, waitHours, odtForced],
  );

  const save = useApiMutation(
    (input: CatalogEntryInput) =>
      catalog?.entry
        ? api.put<CatalogEntry>(`/software/catalog/${catalog.entry.id}`, input)
        : api.post<CatalogEntry>("/software/catalog", input),
    { invalidate: ["/software/catalog", "/software/policies"] },
  );
  const saveDeployment = useApiMutation(
    (input: OfficeDeploymentInput) =>
      dep ? api.put<OfficeDeployment>(`/software/office/deployments/${dep.id}`, input) : api.post<OfficeDeployment>("/software/office/deployments", input),
    { invalidate: ["/software/office/deployments", "/software/autoinstall"] },
  );
  const wantsSave = !!catalog || saveIt;
  const savedInput = (): CatalogEntryInput => ({
    organizationId: pkgOrg,
    name: pkgName.trim(),
    identifier: pkgName.trim(),
    source: "office",
    versionConstraint: "",
    installCommand: catalog?.entry?.installCommand ?? "",
    uninstallCommand: catalog?.entry?.uninstallCommand ?? "",
    notes: catalog?.entry?.notes ?? "",
    enabled: catalog?.entry?.enabled ?? true,
    office: buildSavedRequest(c, options),
  });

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
    if (id === "edition" && !catalog) {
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
    if (id === "save" && deployment) {
      const n = packageNameProblem(depName);
      if (n) p.depName = n;
      if (depOrg === "") p.depOrg = "Choose the organization this deployment belongs to.";
      if (depScope !== "org" && depSite === "") p.depSite = "Choose the site.";
      if (depScope === "group" && depGroup === "") p.depGroup = "Choose the device group.";
      if (!depAccept) p.depAccept = "Accept Microsoft's licence terms for the computers this deployment installs on.";
    } else if (id === "save" && wantsSave) {
      const n = packageNameProblem(pkgName);
      if (n) p.pkgName = n;
      if (pkgOrg === "") p.pkgOrg = "Choose the organization this package belongs to.";
      if (!pkgAccept) p.pkgAccept = "Accept Microsoft's licence terms for the computers this package is applied to.";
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
    if (step === "save" && deployment) {
      saveDeployment.mutate(
        {
          ...(dep ? {} : { organizationId: depOrg }),
          name: depName.trim(),
          scope: depScope,
          siteId: depScope === "org" ? null : depSite || null,
          groupId: depScope === "group" ? depGroup || null : null,
          config: { ...buildSavedRequest(c, options), source: depSource },
          autoInstall: depAuto,
        },
        {
          onSuccess: (d) => {
            toast.success(`Saved ${d.name}.`);
            onClose();
          },
        },
      );
      return;
    }
    if (step === "save" && wantsSave && !saved) {
      save.mutate(savedInput(), {
        onSuccess: (entry) => {
          setSaved(entry);
          toast.success(`Saved ${entry.name}.`);
          if (catalog) onClose();
          else go(index + 1);
        },
      });
      return;
    }
    if (step !== "review") {
      go(index + 1);
      return;
    }
    if (verdicts.isPending || verdicts.isError || refused.length > 0) return;
    start.mutate({ ...body, office: { ...buildRequest(c, options, accept), ...(odtForced ? { odtSource: "uploaded" as const } : {}) } });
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
  const current = steps[index];

  return (
    <form onSubmit={submit} noValidate className="flex min-h-0 flex-col">
      <div className="min-h-0 flex-1 overflow-y-auto px-5 py-4">
        <Stepper steps={steps} index={index} reached={reached} onJump={jump} />
        <h3 className="mt-3 text-sm font-semibold">{current?.title}</h3>
        <div className="mt-3 flex flex-col gap-4">
          {step === "edition" && <EditionStep options={options} c={c} set={set} setFamily={(f) => setC((prev) => defaultChoices(options, f, prev))} />}
          {step === "edition" && !device && !catalog && (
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
          {step === "save" && deployment && (
            <DeploymentStep
              editing={!!dep}
              orgs={orgs.items}
              state={{ name: depName, org: depOrg, scope: depScope, site: depSite, group: depGroup, source: depSource, auto: depAuto, accept: depAccept }}
              placeholder={defaultPackageName(c, options)}
              onChange={(patch) => {
                if (patch.name !== undefined) setDepName(patch.name);
                if (patch.org !== undefined) {
                  setDepOrg(patch.org);
                  setDepSite("");
                  setDepGroup("");
                }
                if (patch.scope !== undefined) setDepScope(patch.scope);
                if (patch.site !== undefined) {
                  setDepSite(patch.site);
                  setDepGroup("");
                }
                if (patch.group !== undefined) setDepGroup(patch.group);
                if (patch.source !== undefined) setDepSource(patch.source);
                if (patch.auto !== undefined) setDepAuto(patch.auto);
                if (patch.accept !== undefined) setDepAccept(patch.accept);
                setProblems({});
              }}
              errors={{
                name: err("depName") ?? fieldError(saveDeployment.error, "name"),
                org: err("depOrg") ?? fieldError(saveDeployment.error, "organizationId"),
                site: err("depSite") ?? fieldError(saveDeployment.error, "siteId"),
                group: err("depGroup") ?? fieldError(saveDeployment.error, "groupId"),
                accept: err("depAccept"),
              }}
            />
          )}
          {step === "save" && !deployment && (
            <SaveStep
              catalog={!!catalog}
              editing={!!catalog?.entry}
              saveIt={saveIt || !!catalog}
              onSaveIt={setSaveIt}
              saved={saved}
              orgs={orgs.items}
              org={pkgOrg}
              onOrg={(v) => {
                setPkgOrg(v);
                setProblems({});
              }}
              name={pkgName}
              placeholder={defaultPackageName(c, options)}
              onName={(v) => {
                setPkgName(v);
                setProblems({});
              }}
              accept={pkgAccept}
              onAccept={(v) => {
                setPkgAccept(v);
                setProblems({});
              }}
              errors={{ name: err("pkgName") ?? fieldError(save.error, "identifier") ?? fieldError(save.error, "name"), org: err("pkgOrg") ?? fieldError(save.error, "organizationId"), accept: err("pkgAccept") }}
            />
          )}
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
              odt={odtOffered ? { everywhere: odtEverywhere, uploaded: odtForced, onChange: setUseUploaded } : undefined}
            />
          )}
          {save.error ? <ServerFieldErrors error={save.error} /> : null}
          {saveDeployment.error ? <ServerFieldErrors error={saveDeployment.error} /> : null}
          <InlineError error={saveDeployment.error} fields={["name", "scope", "siteId", "groupId", "organizationId"]} />
          <InlineError error={save.error} fields={["organizationId", "name", "identifier", "source", "office"]} />
          <InlineError error={start.error} fields={["deviceIds", "action", "manager", "package", "timeoutSeconds", "waitHours", "office.accept"]} />
          {start.error ? <ServerFieldErrors error={start.error} /> : null}
        </div>
      </div>
      <div className="flex flex-wrap items-center justify-end gap-2 border-t border-line px-5 py-3">
        {!device && !catalog && <span className="mr-auto text-sm text-muted tabular-nums">{plural(deviceIds.size, "computer")} selected</span>}
        <Button type="button" onClick={onClose} disabled={start.isPending || save.isPending || saveDeployment.isPending}>
          Cancel
        </Button>
        {index > 0 && (
          <Button type="button" icon={<ArrowLeft className="size-4" aria-hidden />} onClick={() => go(index - 1)} disabled={start.isPending || save.isPending}>
            Back
          </Button>
        )}
        {catalog && step === "save" ? (
          <Button type="submit" variant="primary" loading={save.isPending || saveDeployment.isPending}>
            {deployment ? "Save deployment" : "Save package"}
          </Button>
        ) : step !== "review" ? (
          <Button type="submit" variant="primary" loading={save.isPending} icon={<ArrowRight className="size-4" aria-hidden />}>
            {step === "save" && saveIt && !saved ? "Save and continue" : "Next"}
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

function Stepper({ steps, index, reached, onJump }: { steps: ReturnType<typeof officeSteps>; index: number; reached: number; onJump: (to: number) => void }) {
  return (
    <nav aria-label="Steps">
      <ol className="flex flex-wrap items-center gap-x-1 gap-y-1 text-xs">
        {steps.map((s, i) => {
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
              {i < steps.length - 1 && <span aria-hidden className="hidden text-faint sm:inline">/</span>}
            </li>
          );
        })}
      </ol>
      <p className="sr-only" aria-live="polite">{`Step ${index + 1} of ${steps.length}: ${steps[index]?.title ?? ""}`}</p>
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

/** The last step of a deployment: its name, where it applies, where the files come from, and whether new computers get it. */
function DeploymentStep({ editing, orgs, state, placeholder, onChange, errors }: {
  editing: boolean;
  orgs: { id: string; name: string }[];
  state: { name: string; org: string; scope: SoftwarePolicyScope; site: string; group: string; source: OfficeFilesSource; auto: boolean; accept: boolean };
  placeholder: string;
  onChange: (patch: Partial<{ name: string; org: string; scope: SoftwarePolicyScope; site: string; group: string; source: OfficeFilesSource; auto: boolean; accept: boolean }>) => void;
  errors: { name?: string | null; org?: string | null; site?: string | null; group?: string | null; accept?: string | null };
}) {
  const sites = useSites(state.scope !== "org" ? state.org : null);
  const groups = useList<DeviceGroup>(state.scope === "group" && state.site ? `/sites/${state.site}/device-groups` : null);
  return (
    <>
      <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
        <TextField
          label="Name"
          value={state.name}
          onChange={(e) => onChange({ name: e.target.value })}
          placeholder={placeholder}
          maxLength={128}
          error={errors.name}
          hint="A short name to tell deployments apart."
          autoComplete="off"
        />
        {!editing && (
          <SelectField label="Organization" value={state.org} onChange={(e) => onChange({ org: e.target.value })} error={errors.org}>
            <option value="">Choose…</option>
            {orgs.map((o) => (
              <option key={o.id} value={o.id}>
                {o.name}
              </option>
            ))}
          </SelectField>
        )}
      </div>
      <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-3">
        <SelectField label="Applies to" value={state.scope} onChange={(e) => onChange({ scope: e.target.value as SoftwarePolicyScope, site: "", group: "" })}>
          <option value="org">The whole organization</option>
          <option value="site">One site</option>
          <option value="group">One device group</option>
        </SelectField>
        {state.scope !== "org" && (
          <SelectField label="Site" value={state.site} onChange={(e) => onChange({ site: e.target.value })} error={errors.site}>
            <option value="">Choose…</option>
            {sites.items.map((x) => (
              <option key={x.id} value={x.id}>
                {x.name}
              </option>
            ))}
          </SelectField>
        )}
        {state.scope === "group" && (
          <SelectField label="Device group" value={state.group} onChange={(e) => onChange({ group: e.target.value })} error={errors.group} disabled={!state.site}>
            <option value="">Choose…</option>
            {groups.items.map((g) => (
              <option key={g.id} value={g.id}>
                {g.name}
              </option>
            ))}
          </SelectField>
        )}
      </div>
      <fieldset className="flex flex-col gap-2">
        <legend className="mb-1 text-sm font-medium">Where the computers get the Office files</legend>
        <Choice name="office-files-source" checked={state.source === "microsoft"} onChange={() => onChange({ source: "microsoft" })} title="From Microsoft (recommended)">
          Each computer downloads from Microsoft's servers, 2 to 5 GB per computer.
        </Choice>
        <Choice name="office-files-source" checked={state.source === "easyrmm"} onChange={() => onChange({ source: "easyrmm" })} title="From EasyRMM">
          EasyRMM downloads the files once, keeps them on the server, and sends them to each computer through its agent. No file share or domain is needed. The
          server needs room for about 3 to 4 GB per build, and each computer fetches the same amount from it.
        </Choice>
      </fieldset>
      <Choice type="checkbox" checked={state.auto} onChange={(v) => onChange({ auto: v })} title="Install automatically on new computers">
        When a computer of this scope checks in and does not have this Office, it is installed with nobody pressing a button. A failed install is not repeated at once. Leave it off
        to install by hand with Install now.
      </Choice>
      <Alert tone="info">
        A saved deployment is installed with nobody watching, so it never closes open Office apps (unsaved work would be lost) and never removes older Office. Do those as a
        one-off install.
      </Alert>
      <div>
        <label className="flex items-start gap-2 text-sm">
          <input type="checkbox" className="mt-0.5 size-4 shrink-0 accent-accent" checked={state.accept} onChange={(e) => onChange({ accept: e.target.checked })} aria-invalid={errors.accept ? true : undefined} />
          I accept Microsoft's licence terms for the computers this deployment installs on.
        </label>
        {errors.accept && <p className="mt-1 text-xs text-danger" role="alert">{errors.accept}</p>}
      </div>
    </>
  );
}

/** The "Save these choices" step: the settings become a package in the organization's catalog, which policies can install. */
function SaveStep({ catalog, editing, saveIt, onSaveIt, saved, orgs, org, onOrg, name, placeholder, onName, accept, onAccept, errors }: {
  catalog: boolean;
  editing: boolean;
  saveIt: boolean;
  onSaveIt: (v: boolean) => void;
  saved: CatalogEntry | null;
  orgs: { id: string; name: string }[];
  org: string;
  onOrg: (v: string) => void;
  name: string;
  placeholder: string;
  onName: (v: string) => void;
  accept: boolean;
  onAccept: (v: boolean) => void;
  errors: { name?: string | null; org?: string | null; accept?: string | null };
}) {
  if (saved && !catalog) return <Alert tone="ok">Saved as {saved.name}. Policies can install it from the software catalog.</Alert>;
  return (
    <>
      {!catalog && (
        <Choice type="checkbox" checked={saveIt} onChange={onSaveIt} title="Save these choices for this organization">
          A saved package can be installed by a policy on a whole organization, site or group. Leave it off to just install.
        </Choice>
      )}
      {saveIt && (
        <>
          <div className="grid grid-cols-1 gap-3.5 sm:grid-cols-2">
            <TextField
              label="Package name"
              value={name}
              onChange={(e) => onName(e.target.value)}
              placeholder={placeholder}
              maxLength={128}
              error={errors.name}
              hint="A short name to tell packages apart; the same Office can be saved under different names."
              autoComplete="off"
            />
            {!editing && (
              <SelectField label="Organization" value={org} onChange={(e) => onOrg(e.target.value)} error={errors.org}>
                <option value="">Choose…</option>
                {orgs.map((o) => (
                  <option key={o.id} value={o.id}>
                    {o.name}
                  </option>
                ))}
              </SelectField>
            )}
          </div>
          <Alert tone="info">
            A saved package is installed with nobody watching, so it never closes open Office apps (unsaved work would be lost) and never removes older Office.
            Do those as a one-off install.
          </Alert>
          <div>
            <label className="flex items-start gap-2 text-sm">
              <input type="checkbox" className="mt-0.5 size-4 shrink-0 accent-accent" checked={accept} onChange={(e) => onAccept(e.target.checked)} aria-invalid={errors.accept ? true : undefined} />
              I accept Microsoft's licence terms for the computers this package is applied to.
            </label>
            {errors.accept && <p className="mt-1 text-xs text-danger" role="alert">{errors.accept}</p>}
          </div>
        </>
      )}
    </>
  );
}

const REMOVE_WORDS: Record<OfficeRemoveOld, string> = {
  none: "Other Office versions stay.",
  msi: "Old Office installed with Windows Installer (2016 and older) is removed first.",
  c2r: "The Click-to-Run Office that is installed is removed first.",
  both: "Old Windows Installer Office and the installed Click-to-Run Office are removed first.",
};

function ReviewStep({ options, c, device, deviceCount, verdicts, refused, onDrop, accept, onAccept, acceptError, timeoutSeconds, onTimeout, timeoutError, waitHours, onWait, odt }: {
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
  /** The uploaded Office Deployment Tool choice; absent when no chosen computer's organization has one. */
  odt?: { everywhere: boolean; uploaded: boolean; onChange: (v: boolean) => void };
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
  if (odt) items.push(["Setup tool", odt.uploaded ? "The uploaded Office Deployment Tool" : "Microsoft's download, then the uploaded tool if that fails"]);
  if (c.eea) items.splice(1, 0, ["Product IDs", "EEA and Switzerland, no Teams"]);
  return (
    <>
      <KeyValueList items={items} />
      {productIds(c).length === 0 && <Alert tone="danger">Go back and choose an edition.</Alert>}
      {odt && (
        <Choice type="checkbox" checked={odt.uploaded} disabled={!odt.everywhere} onChange={odt.onChange} title="Use the uploaded Office Deployment Tool">
          {odt.everywhere
            ? "Skips Microsoft's download of the tool, for computers that cannot reach it. Each computer still checks that Microsoft signed it. Without this, a computer tries Microsoft's download first and uses the uploaded tool only if that fails."
            : "Only some of the chosen computers belong to an organization with an uploaded tool, so each computer tries Microsoft's download first and uses the uploaded tool if that fails."}
        </Choice>
      )}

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
