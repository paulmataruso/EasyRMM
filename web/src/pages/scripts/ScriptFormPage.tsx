import { useCallback, useEffect, useId, useState, type FormEvent, type KeyboardEvent, type ReactNode } from "react";
import { Link, useNavigate, useParams, useSearchParams } from "react-router";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useOrganizations, useScriptCategories, useSites } from "../../api/hooks";
import type { Script, ScriptInput, ScriptLevel, Shell } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { useToast } from "../../components/Toast";
import {
  Alert,
  buttonClasses,
  Button,
  Card,
  ErrorState,
  Field,
  InlineError,
  KeyValueList,
  PageHeader,
  Select,
  SelectField,
  Spinner,
  TextareaField,
  TextField,
} from "../../components/ui";
import { ScriptEditor } from "./ScriptEditor";
import { SelfPatchingWarning, TimeoutField } from "./parts";
import { copyName, fallbackText, formatBytes, LIMITS, PLATFORM_NAMES, scriptScope, SHELL_NAMES, SHELL_PLATFORM, SHELLS, utf8Length } from "./scriptText";

const FIELDS = ["name", "description", "shell", "pwshFallback", "body", "timeoutSeconds", "category", "organizationId", "siteId"];

/** /scripts/new, /scripts/new?from=<id> (Duplicate) and /scripts/:id/edit. */
export function ScriptFormPage() {
  const { id } = useParams();
  const [query] = useSearchParams();
  const from = query.get("from");
  if (id) return <EditScript id={id} />;
  return from ? <DuplicateScript id={from} /> : <ScriptForm />;
}

/** The new-script form filled in from another script: Duplicate on a script's page. */
function DuplicateScript({ id }: { id: string }) {
  const source = useApi<Script>(`/scripts/${id}`);
  if (source.isPending) return <Spinner />;
  if (source.isError) return <ErrorState error={source.error} onRetry={() => void source.refetch()} />;
  return <ScriptForm key={source.data.id} copyOf={source.data} />;
}

function EditScript({ id }: { id: string }) {
  const script = useApi<Script>(`/scripts/${id}`);
  if (script.isPending) return <Spinner />;
  if (script.isError) return <ErrorState error={script.error} onRetry={() => void script.refetch()} />;
  if (script.data.builtin) {
    return (
      <>
        <PageHeader title={script.data.name} breadcrumb={<Breadcrumb script={script.data} />} />
        <Alert tone="info" title="This is a built-in script">
          It comes with EasyRMM and is updated when EasyRMM is upgraded, so it cannot be changed.{" "}
          <Link to={`/scripts/new?from=${script.data.id}`} className="font-medium text-accent hover:underline">
            Duplicate it
          </Link>{" "}
          to make your own version.
        </Alert>
      </>
    );
  }
  if (!script.data.canEdit) {
    return (
      <>
        <PageHeader title={script.data.name} breadcrumb={<Breadcrumb script={script.data} />} />
        <Alert tone="info" title="You can run this script but not change it">
          Changing a script takes the Site Administrator role or higher where it runs ({scriptScope(script.data)}).
        </Alert>
      </>
    );
  }
  return <ScriptForm key={script.data.id} script={script.data} />;
}

function Breadcrumb({ script }: { script?: Script }) {
  return (
    <>
      <Link to="/scripts" className="hover:text-fg">
        Scripts
      </Link>
      {script && (
        <>
          <span className="mx-1.5" aria-hidden>
            /
          </span>
          <Link to={`/scripts/${script.id}`} className="hover:text-fg">
            {script.name}
          </Link>
        </>
      )}
    </>
  );
}

/**
 * The form for a new script, for a change to `script`, or for a copy of `copyOf`: a new script that starts with the
 * other's text, shell, timeout, description and category under the name "Copy of …", at a level chosen here.
 */
function ScriptForm({ script, copyOf }: { script?: Script; copyOf?: Script }) {
  const { session } = useAuth();
  const navigate = useNavigate();
  const toast = useToast();
  const orgs = useOrganizations();
  const categories = useScriptCategories();
  const levelId = useId();
  const bodyId = useId();
  const superAdmin = session?.isSuperAdmin === true;
  // What the form starts from.
  const from = script ?? copyOf;
  const startName = script ? script.name : copyOf ? copyName(copyOf.name) : "";

  const [level, setLevel] = useState<ScriptLevel>(superAdmin ? "shared" : "organization");
  const [organizationId, setOrganizationId] = useState("");
  const [siteId, setSiteId] = useState("");
  const [name, setName] = useState(startName);
  const [description, setDescription] = useState(from?.description ?? "");
  const [shell, setShell] = useState<Shell>(from?.shell ?? "powershell");
  const [fallback, setFallback] = useState(from?.pwshFallback ?? false);
  // Only a PowerShell 7 script can fall back; the setting is kept while the shell is changed back and forth.
  const pwshFallback = shell === "pwsh" && fallback;
  const [body, setBody] = useState(from?.body ?? "");
  const [timeoutSeconds, setTimeoutSeconds] = useState(from?.timeoutSeconds ?? LIMITS.defaultTimeout);
  const [category, setCategory] = useState(from?.category ?? "");
  const sites = useSites(level === "site" && organizationId ? organizationId : null);

  const dirty = script
    ? name !== script.name ||
      description !== script.description ||
      shell !== script.shell ||
      pwshFallback !== script.pwshFallback ||
      body !== (script.body ?? "") ||
      timeoutSeconds !== script.timeoutSeconds ||
      category !== script.category
    : name !== startName || description !== (copyOf?.description ?? "") || body !== (copyOf?.body ?? "");
  useEffect(() => {
    if (!dirty) return;
    const warn = (e: BeforeUnloadEvent) => e.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [dirty]);

  // Organizations and sites where the caller may write scripts: site.manage and script.manage go together, and
  // organization administrators hold both for the whole organization.
  const writableOrgs = orgs.items.filter((o) => level === "site" || o.canManage);
  const writableSites = sites.items.filter((s) => s.canManage);
  const noOrgLevel = !orgs.isPending && !orgs.items.some((o) => o.canManage);

  const save = useApiMutation(
    (input: ScriptInput) =>
      script
        ? api.patch<Script>(`/scripts/${script.id}`, {
            name: input.name,
            description: input.description,
            shell: input.shell,
            pwshFallback: input.pwshFallback,
            body: input.body,
            timeoutSeconds: input.timeoutSeconds,
            category: input.category,
          })
        : api.post<Script>("/scripts", input),
    {
      invalidate: ["/scripts"],
      onSuccess: (saved) => {
        toast.success(script ? `Saved ${saved.name}.` : `Added ${saved.name} to the library.`);
        navigate(`/scripts/${saved.id}`);
      },
    },
  );

  const bytes = utf8Length(body);
  const tooBig = bytes > LIMITS.body;
  const [missing, setMissing] = useState<Record<string, string>>({});
  /** A field's own complaint goes once it is edited. */
  const edited = (field: string) =>
    setMissing((m) => {
      if (!(field in m)) return m;
      const { [field]: _gone, ...rest } = m;
      return rest;
    });

  const handleBodyKey = useCallback((e: KeyboardEvent<HTMLTextAreaElement>) => {
    if (e.key !== "Tab") return;
    e.preventDefault();
    const ta = e.currentTarget;
    const val = ta.value;
    const { selectionStart: s, selectionEnd: end } = ta;
    const tab = "    ";
    if (!e.shiftKey && s === end) {
      setBody(val.slice(0, s) + tab + val.slice(end));
      requestAnimationFrame(() => { ta.selectionStart = ta.selectionEnd = s + tab.length; });
      return;
    }
    const lineStart = val.lastIndexOf("\n", s - 1) + 1;
    const lines = val.slice(lineStart, end).split("\n");
    let shift = 0;
    const result = lines.map((ln, i) => {
      if (e.shiftKey) {
        const removed = ln.startsWith(tab) ? tab : ln.match(/^ {1,3}/)?.[0] ?? "";
        if (i === 0) shift = -removed.length;
        return ln.slice(removed.length);
      }
      if (i === 0) shift = tab.length;
      return tab + ln;
    });
    const next = val.slice(0, lineStart) + result.join("\n") + val.slice(end);
    const delta = next.length - val.length;
    setBody(next);
    requestAnimationFrame(() => { ta.selectionStart = s + shift; ta.selectionEnd = end + delta; });
  }, []);

  function submit(e: FormEvent) {
    e.preventDefault();
    const m: Record<string, string> = {};
    if (!name.trim()) m.name = "Enter a name.";
    if (!body.trim()) m.body = "Enter the script.";
    if (!script && level !== "shared" && !organizationId) m.organizationId = "Choose an organization.";
    if (!script && level === "site" && !siteId) m.siteId = "Choose a site.";
    if (timeoutSeconds < LIMITS.minTimeout || timeoutSeconds > LIMITS.maxTimeout) m.timeoutSeconds = "Use a timeout from 1 second to 4 hours.";
    setMissing(m);
    if (Object.keys(m).length > 0 || tooBig) return;
    save.mutate({
      organizationId: level === "shared" ? null : organizationId,
      siteId: level === "site" ? siteId : null,
      name,
      description,
      shell,
      pwshFallback,
      body,
      timeoutSeconds,
      category,
    });
  }

  const err = (field: string) => missing[field] ?? fieldError(save.error, field);
  // The category a script already has stays on offer if this version's list no longer has it.
  const categoryOptions = [...new Set([...categories.items, ...(from?.category ? [from.category] : [])])];

  return (
    <>
      <PageHeader
        breadcrumb={<Breadcrumb script={from} />}
        title={script ? `Edit ${script.name}` : "New script"}
        subtitle={
          script
            ? "Jobs already started keep the version they ran."
            : copyOf
              ? `A copy of ${copyOf.name}${copyOf.builtin ? ", a built-in script" : ""}. Change what you need and choose where it runs: it is saved as a script of your own, and ${copyOf.name} stays as it is.`
              : "Add a script to the library, then run it on devices."
        }
      />
      <form onSubmit={submit} noValidate className="flex flex-col gap-5">
        <Card title="Details">
          <div className="grid grid-cols-1 gap-3.5 md:grid-cols-2">
            <TextField
              label="Name"
              required
              value={name}
              maxLength={LIMITS.name}
              onChange={(e) => {
                setName(e.target.value);
                edited("name");
              }}
              error={err("name")}
              autoFocus={!script}
              className="md:col-span-2"
            />
            <TextareaField
              label="Description"
              value={description}
              maxLength={LIMITS.description}
              onChange={(e) => setDescription(e.target.value)}
              error={err("description")}
              hint="What it does and what arguments it takes. Shown in the library and when running it; blank lines part paragraphs."
              rows={Math.min(12, Math.max(2, (from?.description ?? "").split("\n").length + 1))}
              className="md:col-span-2"
            />
            {script ? (
              <div className="md:col-span-2">
                <KeyValueList narrow items={[["Runs in", <span key="r">{scriptScope(script)}</span>]]} />
                <p className="mt-1 text-xs text-subtle">Set when the script was added.</p>
              </div>
            ) : (
              <>
                <Field label="Runs in" htmlFor={levelId} hint={LEVEL_HINTS[level]}>
                  <Select
                    id={levelId}
                    value={level}
                    onChange={(e) => {
                      setLevel(e.target.value as ScriptLevel);
                      setOrganizationId("");
                      setSiteId("");
                    }}
                  >
                    {superAdmin && <option value="shared">All organizations (shared)</option>}
                    <option value="organization" disabled={noOrgLevel}>
                      One organization
                    </option>
                    <option value="site">One site</option>
                  </Select>
                </Field>
                {level !== "shared" ? (
                  <div className="flex flex-wrap gap-3">
                    <SelectField
                      label="Organization"
                      required
                      value={organizationId}
                      onChange={(e) => {
                        setOrganizationId(e.target.value);
                        setSiteId("");
                        edited("organizationId");
                      }}
                      error={err("organizationId")}
                      disabled={orgs.isPending}
                      className="min-w-44 flex-1"
                    >
                      <option value="">Choose…</option>
                      {writableOrgs.map((o) => (
                        <option key={o.id} value={o.id}>
                          {o.name}
                        </option>
                      ))}
                    </SelectField>
                    {level === "site" && (
                      <SelectField
                        label="Site"
                        required
                        value={siteId}
                        onChange={(e) => {
                          setSiteId(e.target.value);
                          edited("siteId");
                        }}
                        error={err("siteId")}
                        disabled={!organizationId || sites.isPending}
                        className="min-w-44 flex-1"
                      >
                        <option value="">{organizationId && !sites.isPending && writableSites.length === 0 ? "No sites you manage" : "Choose…"}</option>
                        {writableSites.map((s) => (
                          <option key={s.id} value={s.id}>
                            {s.name}
                          </option>
                        ))}
                      </SelectField>
                    )}
                  </div>
                ) : (
                  <div className="hidden md:block" />
                )}
              </>
            )}
            <SelectField label="Shell" value={shell} onChange={(e) => setShell(e.target.value as Shell)} error={err("shell")} hint={`Runs on ${PLATFORM_NAMES[SHELL_PLATFORM[shell]]} devices.`}>
              {SHELLS.map((s) => (
                <option key={s} value={s}>
                  {SHELL_NAMES[s]}
                </option>
              ))}
            </SelectField>
            <TimeoutField
              label="Timeout"
              value={timeoutSeconds}
              onChange={(v) => {
                setTimeoutSeconds(v);
                edited("timeoutSeconds");
              }}
              error={err("timeoutSeconds")}
              hint="Stopped if still running after this. Up to 4 hours; each run can override it."
            />
            {shell === "pwsh" && (
              <SelectField
                label="Where PowerShell 7 is missing"
                value={fallback ? "fallback" : "fail"}
                onChange={(e) => setFallback(e.target.value === "fallback")}
                error={err("pwshFallback")}
                hint={
                  fallback
                    ? "Only for a script written to run in both: some commands, such as Out-File, Set-Content and ConvertFrom-Json, behave differently in 5.1 without an error. Each run records which one it used."
                    : "The run fails without running the script, so a script written for PowerShell 7 never runs in 5.1."
                }
                className="md:col-span-2"
              >
                <option value="fail">{fallbackText(false)}</option>
                <option value="fallback">{fallbackText(true)}</option>
              </SelectField>
            )}
            <SelectField
              label="Category"
              value={category}
              onChange={(e) => setCategory(e.target.value)}
              error={err("category")}
              hint="Optional. The library lists it and can be filtered by it."
            >
              <option value="">None</option>
              {categoryOptions.map((c) => (
                <option key={c} value={c}>
                  {c}
                </option>
              ))}
            </SelectField>
          </div>
        </Card>

        <Card title="Script">
          <Field
            label="Body"
            htmlFor={bodyId}
            required
            error={err("body") ?? (tooBig ? `The script is ${formatBytes(bytes)}; the limit is 64 KiB.` : null)}
            hint={`${formatBytes(bytes)} of 64 KiB.`}
          >
            <ScriptEditor
              id={bodyId}
              shell={shell}
              value={body}
              onValueChange={(v) => {
                setBody(v);
                edited("body");
              }}
              onKeyDown={handleBodyKey}
              rows={20}
              spellCheck={false}
              autoCapitalize="off"
              autoCorrect="off"
              wrap="off"
              aria-invalid={err("body") || tooBig ? true : undefined}
              aria-describedby={`${bodyId}-how`}
              className="font-mono text-xs leading-relaxed"
              placeholder={PLACEHOLDERS[shell]}
            />
          </Field>
          <p id={`${bodyId}-how`} className="mt-2 text-xs text-muted">
            {HOW_IT_RUNS[shell]}
          </p>
          <SelfPatchingWarning shell={shell} body={body} className="mt-3" />
        </Card>

        <InlineError error={save.error} fields={FIELDS} />
        <div className="flex justify-end gap-2">
          <Link to={from ? `/scripts/${from.id}` : "/scripts"} className={buttonClasses("secondary")}>
            Cancel
          </Link>
          <Button type="submit" variant="primary" loading={save.isPending}>
            {script ? "Save changes" : "Add script"}
          </Button>
        </div>
      </form>
    </>
  );
}

const LEVEL_HINTS: Record<ScriptLevel, string> = {
  shared: "Every organization's technicians can run it.",
  organization: "Runs on devices in one organization and its sites.",
  site: "Runs on devices in one site only.",
};

const TEMP_FOLDER = "in a new temporary folder that is removed afterwards";

const HOW_IT_RUNS: Record<Shell, ReactNode> = {
  powershell: (
    <>
      The agent runs the script with Windows PowerShell 5.1 as Local System, {TEMP_FOLDER}, without a profile and with the execution policy bypassed. Arguments
      arrive in <code className="font-mono">$args</code> or a <code className="font-mono">param()</code> block; <code className="font-mono">exit</code> sets the
      exit code.
    </>
  ),
  pwsh: (
    <>
      The agent runs the script with PowerShell 7 as Local System, {TEMP_FOLDER}, without a profile and with the execution policy bypassed. It uses the newest
      PowerShell 7 or later installed in Program Files for the device&rsquo;s processor, from Microsoft&rsquo;s MSI or ZIP, never a preview, a 32-bit build or a
      Microsoft Store install (winget installs the Store package unless given <code className="font-mono">--installer-type wix</code>). Modules load from the
      system&rsquo;s folders only. Arguments arrive in <code className="font-mono">$args</code> or a <code className="font-mono">param()</code> block;{" "}
      <code className="font-mono">exit</code> sets the exit code.
    </>
  ),
  cmd: (
    <>
      The agent runs the script as a batch file with cmd.exe as Local System, {TEMP_FOLDER}. Arguments arrive in quotes as <code className="font-mono">%1</code>,{" "}
      <code className="font-mono">%2</code> and so on (<code className="font-mono">%~1</code> without them), and cannot contain %, double quotes or line breaks; <code className="font-mono">exit /b</code> sets the
      exit code.
    </>
  ),
  bash: <LinuxHow shell="bash" />,
  sh: <LinuxHow shell="sh" />,
  python3: <LinuxHow shell="python3" />,
};

function LinuxHow({ shell }: { shell: Shell }) {
  return (
    <>
      The agent runs the script with {SHELL_NAMES[shell]} as its own user (root on a standard install), {TEMP_FOLDER}. A{" "}
      <code className="font-mono">#!</code> line is ignored. Arguments arrive as {shell === "python3" ? "sys.argv[1:]" : "$1, $2 and so on"}.
    </>
  );
}

const PLACEHOLDERS: Record<Shell, string> = {
  powershell: "Get-CimInstance Win32_LogicalDisk -Filter 'DriveType = 3' |\n  Select-Object DeviceID, @{ n = 'FreeGB'; e = { [math]::Round($_.FreeSpace / 1GB, 1) } }",
  pwsh: "$PSVersionTable.PSVersion.ToString()\nGet-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, LastBootUpTime",
  cmd: "@echo off\nsysteminfo | findstr /B /C:\"OS Name\" /C:\"OS Version\"",
  bash: 'set -euo pipefail\necho "Disk usage on $(hostname):"\ndf -h /',
  sh: "set -eu\nuptime",
  python3: "import platform\nprint(platform.platform())",
};
