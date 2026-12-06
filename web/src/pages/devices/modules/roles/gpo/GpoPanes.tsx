import type { TreeNavItem } from "../../../../../components/TreeNav";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, EmptyState, KeyValueList, Segmented } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { SkeletonTable } from "../../skeletons";
import { failureText, type WinmodOutcome } from "../../winmod";
import { AppLockerPanel } from "./AppLockerPanel";
import { AuditPolicy, Scripts } from "./AuditScriptsPanel";
import { EventLogSettings } from "./EventLogSettings";
import { FirewallPanel } from "./FirewallPanel";
import { NetworkPolicyPanel } from "./NetworkPolicyPanel";
import { PreferencesPanel } from "./PreferencesPanel";
import { RedirectionPanel } from "./RedirectionPanel";
import { RegistryPanel } from "./RegistryPanel";
import { SecurityAccess, SecuritySettings } from "./SecurityPanel";
import { SettingLines } from "./SettingLines";
import { AdmxPolicies, ExtraSettings, TemplatesLoadButton, TemplatesStatus, usePolRead, type Templates } from "./TemplatesPanel";
import { extensionsFor, type View } from "./gpoTree";
import { STATUS_LABEL, versionText } from "./gpoText";
import type { Gpo, GpoReport } from "./types";

/** The words shown on a read-only area the GPO's report has no note for (the report is the source of the note when it has the area). */
const READ_ONLY_FALLBACK = "Read-only here: no supported API changes this. Use the Group Policy Management Console.";

export interface PaneContext {
  device: Device;
  gpo: Gpo;
  /** May this person change the GPO through this controller. */
  can: boolean;
  /** The Group Policy edit permission alone (the registry editor checks the controller itself). */
  canEdit: boolean;
  writable: boolean;
  report: WinmodOutcome<GpoReport> | undefined;
  templates: Templates;
  configuredOnly: boolean;
  setConfiguredOnly: (v: boolean) => void;
  /** The side of the GPO the node is on. */
  scope: "computer" | "user";
  /** Everything below this node of the tree, for a folder's list. */
  children: TreeNavItem[];
  onOpen: (id: string) => void;
}

/** What the GPO is: its state, how current its files are, and what the report flagged. */
export function Overview({ ctx }: { ctx: PaneContext }) {
  const { gpo, report } = ctx;
  const r = report?.data ?? null;
  return (
    <div className="flex flex-col gap-4">
      <KeyValueList
        items={[
          ["Status", <Badge key="s" tone={gpo.status === "AllSettingsEnabled" ? "ok" : "warn"}>{STATUS_LABEL[gpo.status]}</Badge>],
          ["Computer configuration", `${r ? (r.computer.enabled ? "Applies" : "Disabled") : "…"}, ${versionText(gpo.computer)}`],
          ["User configuration", `${r ? (r.user.enabled ? "Applies" : "Disabled") : "…"}, ${versionText(gpo.user)}`],
          ["Modified", r?.modified ? formatDateTime(r.modified) : gpo.modified ? formatDateTime(gpo.modified) : "—"],
        ]}
      />
      {report?.failure && <Alert tone="warn">{failureText(report.failure)}</Alert>}
      {r?.findings.map((f) => (
        <Alert key={f} tone="danger" title="Finding">{f}</Alert>
      ))}
      {r?.truncated && (
        <Alert tone="warn">
          This GPO has more settings than fit here ({r.settings} of {r.total} lines are shown). Open it in the Group Policy Management Console for the rest.
        </Alert>
      )}
      <p className="text-sm text-muted">
        Choose a place in the tree. A number beside it is how many settings this GPO holds there. Double-click a setting, or press Enter on it, to change it.
      </p>
      <FolderList items={ctx.children} onOpen={ctx.onOpen} />
    </div>
  );
}

/** A folder of the tree: what is in it, to open one. */
export function FolderList({ items, onOpen }: { items: TreeNavItem[]; onOpen: (id: string) => void }) {
  if (items.length === 0) return <EmptyState compact title="Nothing here">This place has nothing in it.</EmptyState>;
  return (
    <ul className="divide-y divide-line rounded-md border border-line">
      {items.map((i) => (
        <li key={i.id}>
          <Button variant="ghost" className="w-full justify-between rounded-none px-3 py-2 text-left font-normal" onClick={() => onOpen(i.id)}>
            <span>{i.label}</span>
            {i.count !== undefined && <span className="text-xs text-muted tabular-nums">{i.count}</span>}
          </Button>
        </li>
      ))}
    </ul>
  );
}

/** An area the console cannot change: the reason, said once, and what the GPO holds there. */
export function ReadOnlyArea({ scope, words, report }: { scope: "computer" | "user"; words: string[]; report: WinmodOutcome<GpoReport> | undefined }) {
  const exts = extensionsFor(report?.data ?? null, scope, words);
  const note = exts.find((e) => e.note)?.note || READ_ONLY_FALLBACK;
  return (
    <div className="flex flex-col gap-3">
      <Alert tone="info">{note}</Alert>
      {report?.failure && <Alert tone="warn">{failureText(report.failure)}</Alert>}
      {!report?.data && !report?.failure && <SkeletonTable columns={2} rows={4} />}
      {report?.data && exts.length === 0 && <p className="text-sm text-muted">This GPO holds no settings here.</p>}
      {exts.map((e, i) => (
        <section key={`${e.name}-${i}`} aria-label={e.name || e.kind}>
          <h4 className="mb-1 text-sm font-semibold">{e.name || e.kind} <span className="text-xs font-normal text-muted">({e.settings.length})</span></h4>
          <SettingLines settings={e.settings} />
        </section>
      ))}
    </div>
  );
}

/** The templates' settings of one category: all of them, or only those this GPO configures. */
function Admx({ ctx, scope, category }: { ctx: PaneContext; scope: "computer" | "user"; category: string }) {
  const { device, gpo, templates: t } = ctx;
  const { pol, at, havePol } = usePolRead(device, gpo, false, Boolean(t.st?.ready));
  if (!t.st?.ready) {
    return (
      <div className="flex flex-col gap-3">
        <TemplatesStatus t={t} />
        <div><TemplatesLoadButton t={t} /></div>
      </div>
    );
  }
  return (
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <Segmented
          label="Show"
          value={ctx.configuredOnly ? "configured" : "all"}
          onChange={(v) => ctx.setConfiguredOnly(v === "configured")}
          options={[{ value: "all", label: "All" }, { value: "configured", label: "Configured only" }]}
        />
        <TemplatesLoadButton t={t} />
      </div>
      <TemplatesStatus t={t} />
      <p className="text-xs text-muted">
        {t.st.total} template files from {t.st.source === "central store" ? "the domain's central store" : "the controller's own folder"}, language {t.st.lang}.
        {havePol ? "" : " Reading this GPO's registry policy so each setting shows its state…"}
      </p>
      {pol.data?.failure && <Alert tone="warn">{failureText(pol.data.failure)}</Alert>}
      <AdmxPolicies device={device} gpo={gpo} st={t.st} scope={scope} category={category} configured={ctx.configuredOnly && havePol} at={at} canEdit={ctx.can} />
    </div>
  );
}

/** The right pane of one node: the list of its settings, each opened in a dialog, and "New…" where a new one can be made. */
export function NodePane({ ctx, view }: { ctx: PaneContext; view: View }) {
  const { device, gpo, can } = ctx;
  switch (view.t) {
    case "folder":
      return <FolderList items={ctx.children} onOpen={ctx.onOpen} />;
    case "readonly":
      return <ReadOnlyArea scope={ctx.scope} words={view.words} report={ctx.report} />;
    case "security":
      return <SecuritySettings device={device} gpo={gpo} canEdit={can} groups={view.groups} />;
    case "access":
      return <SecurityAccess device={device} gpo={gpo} canEdit={can} part={view.part} />;
    case "audit":
      return <AuditPolicy device={device} gpo={gpo} canEdit={can} />;
    case "eventlog":
      return <EventLogSettings device={device} gpo={gpo} canEdit={can} />;
    case "scripts":
      return <Scripts device={device} gpo={gpo} canEdit={can} side={view.side} />;
    case "firewall":
      return <FirewallPanel device={device} gpo={gpo} canEdit={can} />;
    case "connection":
      return <NetworkPolicyPanel device={device} gpo={gpo} canEdit={can} part="ipsec" />;
    case "nrpt":
      return <NetworkPolicyPanel device={device} gpo={gpo} canEdit={can} part="nrpt" />;
    case "applocker":
      return <AppLockerPanel device={device} gpo={gpo} canEdit={can} />;
    case "redirection":
      return <RedirectionPanel device={device} gpo={gpo} canEdit={can} />;
    case "prefs":
      return <PreferencesPanel device={device} gpo={gpo} canEdit={can} side={view.side} />;
    case "admx":
      return <Admx ctx={ctx} scope={view.scope} category={view.category} />;
    case "extra":
      return <ExtraSettings device={device} gpo={gpo} scope={view.scope} canEdit={can} />;
    case "registry":
      return <RegistryPanel device={device} gpo={gpo} writable={ctx.writable} canEdit={ctx.canEdit} />;
  }
}
