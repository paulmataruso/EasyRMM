// A Windows computer's WinUtil tab (ADR-0109): the tweaks, toggles, features, fixes, debloat list, DNS providers and applications
// of ChrisTitusTech/winutil, drawn from the catalog the server pinned. Nothing here is a copy of upstream's window: a request
// names keys, the server copies the entries out of the pinned catalog, and EasyRMM's own runner applies, undoes or checks them.
import { useMemo, useRef, useState } from "react";
import { Link } from "react-router";
import { api } from "../../api/client";
import { useApi, useApiMutation, useList } from "../../api/hooks";
import type { Device, Job, JobRun, WinUtilAction, WinUtilCatalog, WinUtilDeviceState, WinUtilItem, WinUtilRunInput } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, Card, ErrorState, InlineError, Spinner, TextField, Select, Tabs } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { RunStatusBadge } from "../scripts/parts";
import { isOpen } from "../scripts/scriptText";
import { ACTION_WORDS, allowed, appsByCategory, groups, itemBadge, presetSelection, summaryLines, type Selection } from "./winutilText";
import { useUrlState } from "../../lib/urlState";

type Tab = string;

export function DeviceWinUtil({ device }: { device: Device }) {
  const { can, canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const canRun = canAt("winutil.run", at);
  const canApps = canAt("software.manage", at);
  const catalog = useApi<WinUtilCatalog>("/winutil/catalog", undefined, { staleTime: 5 * 60_000 });
  // When this page last sent a run: the refresh right after it can come before the agent's answer is recorded and with no run open,
  // so for a minute after a run the states are read every 4 seconds, not every 30.
  const sentAt = useRef(0);
  const state = useApi<WinUtilDeviceState>(`/devices/${device.id}/winutil`, undefined, {
    refetchInterval: (data) => (data?.busy || Date.now() - sentAt.current < 60_000 ? 4_000 : 30_000),
  });
  const url = useUrlState();
  const tab: Tab = url.get("winutil") || "tweaks";
  const setTab = (t: Tab) => url.go({ winutil: t === "tweaks" ? null : t });
  const [chosen, setChosen] = useState<Selection>({});
  const [restorePoint, setRestorePoint] = useState(false);
  const [asking, setAsking] = useState<WinUtilAction | null>(null);
  const toast = useToast();

  const rows = useMemo(() => new Map((state.data?.items ?? []).map((r) => [r.key, r])), [state.data]);
  const run = useApiMutation((body: WinUtilRunInput) => api.post<Job>(`/devices/${device.id}/winutil/runs`, body), {
    invalidate: [`/devices/${device.id}/winutil`, "/jobs", "/job-runs"],
    onSuccess: (_job, body) => {
      sentAt.current = Date.now();
      setAsking(null);
      if (body.action !== "check") setChosen({});
      toast.success(
        body.action === "check"
          ? "Reading the computer. The states update here when the agent reports."
          : `${ACTION_WORDS[body.action].past} ${body.items.length} item${body.items.length === 1 ? "" : "s"}. The output shows below while the agent works.`,
      );
    },
  });

  if (catalog.isPending || state.isPending) return <Spinner />;
  if (catalog.isError) return <ErrorState error={catalog.error} onRetry={() => void catalog.refetch()} />;
  if (state.isError) return <ErrorState error={state.error} onRetry={() => void state.refetch()} />;
  const cat = catalog.data;
  const st = state.data;
  const server = st.server;
  const tabs = [...cat.tabs.map((t) => ({ id: t.id as string, label: t.label })), { id: "apps", label: "Applications" }];
  const gate = allowed(cat.items, chosen, server);
  const tabItems = cat.items.filter((i) => i.tab === tab);
  const choose = (item: WinUtilItem, on: boolean, choice?: string) =>
    setChosen((c) => {
      const next = { ...c };
      if (on) next[item.key] = choice ?? c[item.key] ?? item.choices?.[0]?.name ?? "";
      else delete next[item.key];
      return next;
    });
  const checkable = tabItems.filter((i) => i.checkable);

  return (
    <div className="flex flex-col gap-5">
      <Card title="WinUtil">
        <p className="text-sm text-muted">
          Windows tweaks, toggles, optional features, fixes, the debloat list and applications from Chris Titus Tech&apos;s WinUtil (MIT licence), release{" "}
          <span className="font-mono">{cat.catalog}</span>. EasyRMM pins that release, shows its items here, and runs them on this computer through the agent: nothing is
          downloaded when you press a button, and every run is recorded in the audit log. A setting that belongs to a person (dark mode, the taskbar, file
          extensions) is applied to every user on the computer and to the profile new users start from.
        </p>
        {server && (
          <Alert tone="info" title="This is a Windows Server" className="mt-3">
            Tweaks, toggles and the debloat list change what a client edition of Windows shows, so they are read only here. Features, fixes, DNS and applications are available.
          </Alert>
        )}
        {st.busy && (
          <Alert tone="info" className="mt-3">
            A WinUtil run is open on this computer. One change at a time: the next can start when it ends.
          </Alert>
        )}
        {!canRun && (
          <p className="mt-3 text-xs text-muted">
            You can read what is known of this computer. Applying, undoing and checking items needs the winutil.run permission (Site Administrator and above).
          </p>
        )}
      </Card>

      <div>
        <Tabs tabs={tabs} active={tab} onChange={setTab} />
        {tab === "apps" ? (
          <Applications device={device} catalog={cat} canInstall={canApps} />
        ) : (
          <>
            {canRun && (
              <Toolbar
                catalog={cat}
                tab={tab}
                chosenCount={Object.keys(chosen).length}
                onPreset={(name) => setChosen((c) => ({ ...c, ...presetSelection(cat, name) }))}
                onClear={() => setChosen({})}
                onCheckTab={() => run.mutate({ action: "check", items: checkable.map((i) => ({ key: i.key })), restorePoint: false, confirm: { agreed: false } })}
                checking={run.isPending && run.variables?.action === "check"}
                canCheckTab={checkable.length > 0 && !st.busy}
              />
            )}
            <div className="flex flex-col gap-5">
              {groups(cat.items, tab).map((g) => (
                <Card key={g.name} title={g.name} padded={false}>
                  <ul className="divide-y divide-line">
                    {g.items.map((item) => (
                      <ItemRow
                        key={item.key}
                        item={item}
                        row={rows.get(item.key)}
                        selected={item.key in chosen}
                        choice={chosen[item.key]}
                        disabled={!canRun || (server && !item.servers)}
                        serverBlocked={server && !item.servers}
                        onChoose={(on, choice) => choose(item, on, choice)}
                      />
                    ))}
                  </ul>
                </Card>
              ))}
              {tabItems.length === 0 && <p className="text-sm text-muted">Nothing in this tab.</p>}
            </div>
          </>
        )}
      </div>

      {canRun && tab !== "apps" && Object.keys(chosen).length > 0 && (
        <div className="sticky bottom-0 z-10 flex flex-wrap items-center gap-3 rounded-lg border border-line bg-surface p-3 shadow-lg" role="region" aria-label="Chosen items">
          <span className="text-sm font-medium">{Object.keys(chosen).length} chosen</span>
          <label className="flex items-center gap-2 text-sm">
            <input type="checkbox" className="size-4 accent-accent" checked={restorePoint} onChange={(e) => setRestorePoint(e.target.checked)} />
            Make a restore point first
          </label>
          <div className="ml-auto flex flex-wrap gap-2">
            <Button size="sm" variant="secondary" disabled={!gate.check || st.busy} onClick={() => run.mutate({ action: "check", items: gate.picked.map((i) => ({ key: i.key })), restorePoint: false, confirm: { agreed: false } })}>
              Check
            </Button>
            <Button size="sm" variant="secondary" disabled={!gate.undo || st.busy} title={gate.undo ? undefined : "An item chosen cannot be undone."} onClick={() => setAsking("undo")}>
              Undo
            </Button>
            <Button size="sm" disabled={!gate.apply || st.busy} onClick={() => setAsking("apply")}>
              Apply
            </Button>
          </div>
        </div>
      )}
      {run.isError && !asking && <InlineError error={run.error} />}

      <Runs deviceId={device.id} canView={can("job.view")} />
      <Omitted catalog={cat} />

      {asking && asking !== "check" && (
        <ConfirmRun
          device={device}
          action={asking}
          picked={gate.picked}
          chosen={chosen}
          restorePoint={restorePoint}
          loading={run.isPending}
          error={run.error}
          onClose={() => setAsking(null)}
          onConfirm={(typed) =>
            run.mutate({
              action: asking,
              items: gate.picked.map((i) => ({ key: i.key, choice: chosen[i.key] || undefined })),
              restorePoint: asking === "apply" && restorePoint,
              confirm: { agreed: true, typed: typed || undefined },
            })
          }
        />
      )}
    </div>
  );
}

function Toolbar({ catalog, tab, chosenCount, onPreset, onClear, onCheckTab, checking, canCheckTab }: {
  catalog: WinUtilCatalog;
  tab: string;
  chosenCount: number;
  onPreset: (name: string) => void;
  onClear: () => void;
  onCheckTab: () => void;
  checking: boolean;
  canCheckTab: boolean;
}) {
  const presets = Object.keys(catalog.presets);
  return (
    <div className="mb-4 flex flex-wrap items-center gap-2">
      {tab === "tweaks" && presets.length > 0 && (
        <Select aria-label="Choose a preset" className="w-52" value="" onChange={(e) => e.target.value && onPreset(e.target.value)}>
          <option value="">Choose a preset…</option>
          {presets.map((p) => (
            <option key={p} value={p}>
              {p}
            </option>
          ))}
        </Select>
      )}
      <Button size="sm" variant="secondary" loading={checking} disabled={!canCheckTab} onClick={onCheckTab}>
        Check this tab
      </Button>
      {chosenCount > 0 && (
        <Button size="sm" variant="ghost" onClick={onClear}>
          Clear choice
        </Button>
      )}
    </div>
  );
}

function ItemRow({ item, row, selected, choice, disabled, serverBlocked, onChoose }: {
  item: WinUtilItem;
  row: ReturnType<Map<string, import("../../api/types").WinUtilItemRow>["get"]>;
  selected: boolean;
  choice: string | undefined;
  disabled: boolean;
  serverBlocked: boolean;
  onChoose: (on: boolean, choice?: string) => void;
}) {
  const badge = itemBadge(item, row);
  return (
    <li className="flex items-start gap-3 px-4 py-3">
      <input
        type="checkbox"
        aria-label={`Choose ${item.label}`}
        className="mt-1 size-4 accent-accent"
        checked={selected}
        disabled={disabled}
        onChange={(e) => onChoose(e.target.checked)}
      />
      <div className="min-w-0 flex-1">
        <div className="flex flex-wrap items-center gap-2">
          <span className="font-medium break-words">{item.label}</span>
          {badge && (
            <Badge tone={badge.tone} title={badge.title}>
              {badge.label}
            </Badge>
          )}
          {item.dangerous ? <Badge tone="danger">Can break something</Badge> : item.caution ? <Badge tone="warn">Caution</Badge> : null}
          {item.needsUser && <Badge tone="neutral" title="Applied to every user on the computer and to the profile new users start from.">Every user</Badge>}
          {item.needsReboot && <Badge tone="neutral">Restart needed</Badge>}
          {item.needsInternet && <Badge tone="neutral">Needs internet</Badge>}
          {!item.reversible && <Badge tone="neutral" title="There is nothing to undo it with.">Cannot be undone</Badge>}
          {item.partial && <Badge tone="warn" title="Undo puts back its settings, not what its script steps did.">Undo is partial</Badge>}
        </div>
        {item.description && <p className="mt-0.5 text-sm text-muted">{item.description}</p>}
        {item.warning && <p className="mt-1 text-xs text-warn">{item.warning}</p>}
        {serverBlocked && <p className="mt-1 text-xs text-muted">Not offered on a server.</p>}
        {row?.state === "failed" && row.message && <p className="mt-1 text-xs break-words text-danger">{row.message}</p>}
        {item.choices && item.choices.length > 0 && (
          <div className="mt-2 max-w-xs">
            <Select
              aria-label={`Setting of ${item.label}`}
              disabled={disabled}
              value={choice ?? item.choices[0]?.name ?? ""}
              onChange={(e) => onChoose(true, e.target.value)}
            >
              {item.choices.map((c) => (
                <option key={c.name} value={c.name}>
                  {c.name}
                  {c.description ? ` (${c.description})` : ""}
                </option>
              ))}
            </Select>
          </div>
        )}
      </div>
    </li>
  );
}

function ConfirmRun({ device, action, picked, chosen, restorePoint, loading, error, onClose, onConfirm }: {
  device: Device;
  action: "apply" | "undo";
  picked: WinUtilItem[];
  chosen: Selection;
  restorePoint: boolean;
  loading: boolean;
  error: unknown;
  onClose: () => void;
  onConfirm: (typed: string) => void;
}) {
  const [agreed, setAgreed] = useState(false);
  const [typed, setTyped] = useState("");
  const dangerous = picked.filter((i) => i.dangerous);
  const needsName = dangerous.length > 0;
  const nameOk = !needsName || typed.trim().toLowerCase() === device.name.toLowerCase();
  const warnings = picked.filter((i) => i.warning);
  const title = `${ACTION_WORDS[action].verb} ${picked.length} item${picked.length === 1 ? "" : "s"} on ${device.name}`;
  return (
    <Dialog
      open
      onClose={onClose}
      size="lg"
      title={title}
      footer={
        <>
          <Button variant="secondary" onClick={onClose}>
            Cancel
          </Button>
          <Button variant={needsName ? "danger" : "primary"} loading={loading} disabled={!agreed || !nameOk} onClick={() => onConfirm(typed)}>
            {ACTION_WORDS[action].button}
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <ul className="list-disc pl-5">
          {summaryLines(picked, chosen, action).map((l) => (
            <li key={l}>{l}</li>
          ))}
        </ul>
        {action === "apply" && restorePoint && <p>A restore point is made first. If it cannot be made, nothing is changed.</p>}
        {action === "undo" && <p>Each item goes back to what the computer held before EasyRMM applied it. An item EasyRMM did not apply goes back to Windows&apos; own default.</p>}
        {warnings.length > 0 && (
          <Alert tone="warn" title="Read before you continue">
            <ul className="list-disc pl-5">
              {warnings.map((i) => (
                <li key={i.key}>
                  <strong>{i.label}.</strong> {i.warning}
                </li>
              ))}
            </ul>
          </Alert>
        )}
        {picked.some((i) => i.needsReboot) && <p className="text-muted">Some of these take effect at the next restart. EasyRMM does not restart the computer.</p>}
        {picked.some((i) => i.needsUser) && <p className="text-muted">Per-user settings are written to every user&apos;s profile on this computer, signed in or not, and to the default profile.</p>}
        <label className="flex items-start gap-2">
          <input type="checkbox" className="mt-1 size-4 accent-accent" checked={agreed} onChange={(e) => setAgreed(e.target.checked)} />
          <span>I have read what this does, and it is recorded in the audit log.</span>
        </label>
        {needsName && (
          <TextField
            label={`Type the computer's name (${device.name}) to confirm`}
            hint={`${dangerous.map((i) => i.label).join(", ")} can remove something the computer relies on.`}
            value={typed}
            onChange={(e) => setTyped(e.target.value)}
            autoComplete="off"
          />
        )}
        {error != null && <InlineError error={error} />}
      </div>
    </Dialog>
  );
}

function Applications({ device, catalog, canInstall }: { device: Device; catalog: WinUtilCatalog; canInstall: boolean }) {
  const toast = useToast();
  const [manager, setManager] = useState<"winget" | "chocolatey">("winget");
  const [search, setSearch] = useState("");
  const [chosen, setChosen] = useState<Set<string>>(new Set());
  const install = useApiMutation((body: { manager: string; apps: string[] }) => api.post<{ jobs: Job[] }>(`/devices/${device.id}/winutil/apps`, body), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: (r) => {
      setChosen(new Set());
      toast.success(`Started ${r.jobs.length} install${r.jobs.length === 1 ? "" : "s"}. They run as the Software tab's package jobs; follow them in Jobs.`);
    },
  });
  const list = appsByCategory(catalog.apps, search, manager);
  const toggle = (key: string, on: boolean) =>
    setChosen((c) => {
      const next = new Set(c);
      if (on) next.add(key);
      else next.delete(key);
      return next;
    });
  // An app with no package for the manager is not shown; what was chosen under the other manager is dropped with it.
  const visible = new Set(list.flatMap((g) => g.apps.map((a) => a.key)));
  const keys = [...chosen].filter((k) => visible.has(k));
  return (
    <div className="flex flex-col gap-4">
      <p className="text-sm text-muted">
        Applications install through the package jobs of the Software tab, with the package id upstream lists for the manager you choose. They need the winget or Chocolatey that is on the computer, and its internet access.
      </p>
      <div className="flex flex-wrap items-end gap-3">
        <TextField label="Find an application" value={search} onChange={(e) => setSearch(e.target.value)} className="w-64" />
        <label className="flex flex-col gap-1 text-sm font-medium">
          Package manager
          <Select value={manager} onChange={(e) => setManager(e.target.value as "winget" | "chocolatey")}>
            <option value="winget">winget</option>
            <option value="chocolatey">Chocolatey</option>
          </Select>
        </label>
        {canInstall && (
          <Button disabled={keys.length === 0} loading={install.isPending} onClick={() => install.mutate({ manager, apps: keys })}>
            Install {keys.length > 0 ? keys.length : ""} selected
          </Button>
        )}
      </div>
      {!canInstall && <p className="text-xs text-muted">Installing applications needs the software.manage permission.</p>}
      {install.isError && <InlineError error={install.error} />}
      {list.map((g) => (
        <Card key={g.name} title={g.name} padded={false}>
          <ul className="grid divide-y divide-line md:grid-cols-2 md:divide-y-0">
            {g.apps.map((a) => (
              <li key={a.key} className="flex items-start gap-3 px-4 py-2">
                <input
                  type="checkbox"
                  aria-label={`Choose ${a.name}`}
                  className="mt-1 size-4 accent-accent"
                  disabled={!canInstall}
                  checked={chosen.has(a.key)}
                  onChange={(e) => toggle(a.key, e.target.checked)}
                />
                <div className="min-w-0">
                  <span className="font-medium break-words">{a.name}</span> {a.foss && <Badge tone="ok">Open source</Badge>}
                  <p className="text-xs text-muted">{a.description}</p>
                </div>
              </li>
            ))}
          </ul>
        </Card>
      ))}
      {list.length === 0 && <p className="text-sm text-muted">No application matches.</p>}
    </div>
  );
}

function Runs({ deviceId, canView }: { deviceId: string; canView: boolean }) {
  const runs = useList<JobRun>(canView ? "/job-runs" : null, { deviceId, kind: "winutil" }, {
    refetchInterval: (data) => (data?.items.some((r) => isOpen(r.status)) ? 4_000 : 60_000),
  });
  const mine = runs.items.slice(0, 6);
  if (!canView || mine.length === 0) return null;
  return (
    <Card title="Recent runs">
      <ul className="divide-y divide-line overflow-hidden rounded-lg border border-line text-sm">
        {mine.map((r) => (
          <li key={r.id} className="flex flex-wrap items-center justify-between gap-2 px-3 py-2">
            <span className="min-w-0 break-words">{r.scriptName}</span>
            <span className="flex items-center gap-3 text-xs text-muted">
              <RunStatusBadge status={r.status} cancelRequested={r.cancelRequested} />
              <span>{formatRelative(r.createdAt)}</span>
              <Link to={`/jobs/${r.jobId}/runs/${r.id}`} className="text-accent hover:underline">
                Output
              </Link>
            </span>
          </li>
        ))}
      </ul>
    </Card>
  );
}

function Omitted({ catalog }: { catalog: WinUtilCatalog }) {
  if (catalog.omitted.length === 0) return null;
  return (
    <details className="rounded-lg border border-line px-4 py-3 text-sm">
      <summary className="cursor-pointer font-medium">Left out of WinUtil&apos;s list ({catalog.omitted.length})</summary>
      <p className="mt-2 text-muted">
        Upstream has these, and EasyRMM does not offer them: each downloads and runs something that is not pinned, stores a password, or only opens a window on a screen.
      </p>
      <ul className="mt-2 divide-y divide-line">
        {catalog.omitted.map((o) => (
          <li key={o.key} className="py-1.5">
            <span className="font-medium">{o.label}</span>
            <span className="block text-xs text-muted">{o.reason}</span>
          </li>
        ))}
      </ul>
    </details>
  );
}
