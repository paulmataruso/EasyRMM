import { useCallback, useMemo, useState } from "react";
import { ArrowLeft, ExternalLink } from "lucide-react";
import { useApi } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { ResizableNav, TreeNav } from "../../../../../components/TreeNav";
import { Alert, Badge, Button, InlineError } from "../../../../../components/ui";
import { SkeletonKeyValue } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import { categoryItems, type TreeNode } from "./admx";
import { NodePane, Overview, type PaneContext } from "./GpoPanes";
import { PendingBar, PendingHost, type Staged } from "./PendingChanges";
import { useTemplates } from "./TemplatesPanel";
import { adminId, editorNodes, parseCategory, ROOT, scopeOf, treeItems, type View } from "./gpoTree";
import { openGpoWindow } from "./gpoWindow";
import { MODULE } from "./gpoText";
import type { Gpo, GpoDetail, GpoReport } from "./types";
import { useUrlState } from "../../../../../lib/urlState";

/**
 * The editor of one GPO, laid out like the Group Policy Management Editor: the GPO's tree on the left, the settings of the chosen place on
 * the right. A setting opens in a dialog (double-click or Enter), "New…" adds where Group Policy Management allows adding, and what an area
 * cannot do is said once, in its pane. Every change still goes through the same actions as before, with their reason, typed-name guard for
 * the Default policies and second-person approval. It works in the page and in a window of its own.
 */
export function GpoEditor({ device, gpo, writable, canEdit, popped = false, onClose }: {
  device: Device;
  gpo: Gpo;
  writable: boolean;
  /** The Group Policy manage permission. */
  canEdit: boolean;
  /** Running in a window of its own: no pop-out button, and no way back to a list. */
  popped?: boolean;
  onClose?: () => void;
}) {
  const g = gpo;
  const report = useWinmodRead<GpoReport>(device.id, `${MODULE}.gpo_report`, { id: gpo.id });
  const templates = useTemplates(device);
  const tree = useApi<TreeNode[]>(templates.st?.ready ? `/devices/${device.id}/gpo/admx/tree` : null, { h: templates.st?.hash ?? "" });
  const categories = useMemo(() => categoryItems(tree.data), [tree.data]);
  const nodes = useMemo(() => editorNodes(), []);
  const items = useMemo(() => treeItems(nodes, report.data?.data ?? null, categories), [nodes, report.data?.data, categories]);
  const url = useUrlState();
  const active = url.get("node") || ROOT;
  const setActive = (id: string) => url.go({ node: id === ROOT ? null : id });
  const [configuredOnly, setConfiguredOnly] = useState(false);
  const [staged, setStaged] = useState<Record<string, Staged>>({});
  const [blocked, setBlocked] = useState(false);
  const can = canEdit && writable;

  const setStagedFor = useCallback((key: string, s: Staged | null) => {
    setStaged((cur) => {
      if (s === null) {
        if (!(key in cur)) return cur;
        const rest = { ...cur };
        delete rest[key];
        return rest;
      }
      return { ...cur, [key]: s };
    });
  }, []);

  const labelOf = (id: string) => (id === ROOT ? g.name : (items.find((i) => i.id === id)?.label ?? id));
  const path = (id: string): string[] => {
    const out: string[] = [];
    let at: string | null | undefined = id;
    while (at && out.length < 16) {
      out.unshift(labelOf(at));
      at = items.find((i) => i.id === at)?.parent;
    }
    return id === ROOT ? [g.name] : out;
  };
  const viewOf = (id: string): View => {
    const cat = parseCategory(id);
    if (cat) return { t: "admx", scope: cat.scope, category: cat.category };
    return nodes.find((n) => n.id === id)?.view ?? { t: "folder" };
  };

  const ctxFor = (id: string): PaneContext => ({
    device, gpo: g, can, canEdit, writable, report: report.data, templates, configuredOnly, setConfiguredOnly,
    scope: scopeOf(id),
    children: items.filter((i) => (id === ROOT ? !i.parent : i.parent === id)),
    onOpen: setActive,
  });

  // A pane that holds staged changes stays alive (hidden) while another place is open, so nothing is lost by looking elsewhere.
  const alive = [active, ...Object.keys(staged).filter((k) => k !== active)];
  const entries = Object.entries(staged).map(([key, s]) => ({ key, label: labelOf(key), staged: s }));
  const crumbs = path(active);
  const isAdminRoot = active === adminId("computer") || active === adminId("user");

  return (
    <div className="flex flex-col gap-3">
      <div className="flex flex-wrap items-center gap-3">
        {!popped && onClose && (
          <Button size="sm" variant="ghost" icon={<ArrowLeft className="size-3.5" aria-hidden />} onClick={onClose}>All GPOs</Button>
        )}
        <h2 className="text-base font-semibold">{g.name}</h2>
        {g.default && <Badge tone="info">Default</Badge>}
        <div className="flex-1" />
        {!popped && (
          <Button size="sm" icon={<ExternalLink className="size-3.5" aria-hidden />} onClick={() => setBlocked(!openGpoWindow(device.id, g.id))} title="Open this editor in a window of its own">
            Pop out
          </Button>
        )}
      </div>
      {blocked && <Alert tone="warn">The browser blocked the new window. Allow pop-ups for this site, then try again.</Alert>}
      {!can && <Alert tone="info">Changes need the Group Policy manage permission, and the controller the domain&apos;s changes go through.</Alert>}
      <PendingBar entries={entries} />
      <ResizableNav
        title="Group Policy"
        storeKey="easyrmm.gpoedit.nav"
        tall={popped}
        aside={<TreeNav label="Group Policy tree" allLabel={g.name} items={items} active={active} onChange={setActive} />}
      >
        <div className="flex min-w-0 flex-col gap-3">
          <nav aria-label="Where you are" className="text-sm text-muted">
            {crumbs.map((c, i) => (
              <span key={`${c}-${i}`}>
                {i > 0 && <span aria-hidden className="px-1.5">›</span>}
                {i === crumbs.length - 1 ? <h3 className="inline font-semibold text-fg">{c}</h3> : c}
              </span>
            ))}
          </nav>
          {isAdminRoot && <p className="text-xs text-muted">Every setting of the templates is in the tree by its category; choose one to see only its settings.</p>}
          {alive.map((id) => (
            <div key={id || "root"} hidden={id !== active}>
              <PendingHost nodeKey={id} set={setStagedFor}>
                {id === ROOT ? <Overview ctx={ctxFor(id)} /> : <NodePane ctx={ctxFor(id)} view={viewOf(id)} />}
              </PendingHost>
            </div>
          ))}
        </div>
      </ResizableNav>
    </div>
  );
}

/**
 * The editor of the GPO with this identifier. The GPO is read first, so every change names the versions the person is looking at; what the
 * list already knew of it shows meanwhile. It is read again as it changes, and the editor follows.
 */
export function GpoEditorLoader({ device, gpoId, initial, writable, canEdit, popped, onClose }: {
  device: Device;
  gpoId: string;
  initial?: Gpo;
  writable: boolean;
  canEdit: boolean;
  popped?: boolean;
  onClose?: () => void;
}) {
  const detail = useWinmodRead<GpoDetail>(device.id, `${MODULE}.gpo_get`, { id: gpoId });
  const gpo: Gpo | undefined = detail.data?.data ?? initial;
  if (!gpo) {
    return (
      <div className="flex flex-col gap-3">
        <InlineError error={detail.error} />
        {detail.data?.failure && <Alert tone="warn">{failureText(detail.data.failure)}</Alert>}
        {detail.data?.lost && <Alert tone="warn">{detail.data.lost}</Alert>}
        {!detail.data?.failure && !detail.data?.lost && !detail.error && <SkeletonKeyValue rows={4} />}
      </div>
    );
  }
  return <GpoEditor device={device} gpo={gpo} writable={writable} canEdit={canEdit} popped={popped} onClose={onClose} />;
}
