import { useMemo, useState } from "react";
import { MoreHorizontal } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Card, EmptyState, IconButton, InlineError, Skeleton } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { RowMenu, type RowMenuItem } from "../../../../../nav/RowMenu";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";
import type { VmDetail } from "../types";
import { useWinmodRead } from "../../winmod";
import { CHECKPOINT_NODE_ACTIONS, type CheckpointNodeAction, type CheckpointRef } from "./nodeActions";
import { checkpointTypeText, snapshotTypeLabel } from "./text";
import { buildTree, type CheckpointList, type TreeNode } from "./tree";

interface Open {
  node: TreeNode;
  anchor: HTMLElement;
}

/** A VM's checkpoints as a tree, with "Now" under the checkpoint the VM runs on. Each node has the same menu on a click and a right-click. */
export function CheckpointsView({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const can = (p: Parameters<typeof canAt>[0]) => canAt(p, { organizationId: device.organizationId, siteId: device.siteId });
  const read = useWinmodRead<CheckpointList>(device.id, "hyperv.checkpoint_list", { vmId: vm.id });
  const [menu, setMenu] = useState<Open | null>(null);
  const [active, setActive] = useState<{ action: CheckpointNodeAction; ref: CheckpointRef } | null>(null);
  const list = read.data?.data ?? null;
  const tree = useMemo(() => (list ? buildTree(list.items, list.now) : null), [list]);
  const offline = read.data?.offline === true;
  const failure = read.data?.failure ?? null;

  if (read.isPending && !read.data) return <Skeleton className="h-40 w-full" />;
  if (failure && !list) return <InlineError error={new Error(refusalText(failure))} />;
  if (!list || !tree) return <EmptyState title="Checkpoints cannot be read now">{read.data?.lost ?? "The computer has not been read yet."}</EmptyState>;

  const items = (n: TreeNode): RowMenuItem[] => {
    const ref: CheckpointRef = { id: n.checkpoint.id, name: n.checkpoint.name, type: n.checkpoint.type, hasChildren: n.hasChildren };
    return CHECKPOINT_NODE_ACTIONS.filter((a) => can(a.permission) && (!a.when || a.when(ref)))
      .slice()
      .sort((x, y) => x.order - y.order)
      .map((a) => {
        const blocked = offline && a.tier > 1;
        return {
          key: a.key,
          label: blocked ? `${a.label} (${OFFLINE_REASON.toLowerCase().replace(/\.$/, "")})` : a.label,
          tone: a.tone,
          disabled: blocked,
          onSelect: () => setActive({ action: a, ref }),
        };
      });
  };
  const Dialog = active?.action.dialog;
  const nowRow = (key: string, depth: number) => (
    <li key={key} className="flex items-center gap-2 py-1.5 text-sm" style={{ paddingLeft: `${depth * 20 + 12}px` }}>
      <Badge tone="accent">Now</Badge>
      <span className="text-muted">{vm.name} as it is now</span>
    </li>
  );

  return (
    <div className="flex flex-col gap-3">
      {list.truncated && <Alert tone="info">The list shows the first 500 of {list.total} checkpoints.</Alert>}
      <Card title="Checkpoints">
        <p className="mb-3 text-sm text-muted">{checkpointTypeText(list.checkpointType)}</p>
        {list.items.length === 0 ? (
          <EmptyState compact title="No checkpoints yet">Use Create checkpoint in the menu of this virtual machine to keep a restore point.</EmptyState>
        ) : (
          <ul className="divide-y divide-line rounded-md border border-line" aria-label="Checkpoints">
            {tree.nodes.flatMap((n) => {
              const kids = items(n);
              const row = (
                <li
                  key={n.checkpoint.id}
                  className="flex items-center gap-2 py-1.5 pr-2 text-sm"
                  style={{ paddingLeft: `${n.depth * 20 + 12}px` }}
                  onContextMenu={(e) => {
                    if (kids.length === 0) return;
                    e.preventDefault();
                    setMenu({ node: n, anchor: e.currentTarget });
                  }}
                >
                  <span className="min-w-0 flex-1 truncate font-medium" title={n.checkpoint.name}>{n.checkpoint.name}</span>
                  <Badge tone={n.checkpoint.type === "recovery" ? "warn" : "neutral"}>{snapshotTypeLabel(n.checkpoint.type)}</Badge>
                  <span className="hidden text-xs text-muted sm:inline">{formatDateTime(n.checkpoint.created)}</span>
                  {kids.length > 0 && (
                    <IconButton label={`Actions for ${n.checkpoint.name}`} onClick={(e) => setMenu({ node: n, anchor: e.currentTarget })}>
                      <MoreHorizontal className="size-4" aria-hidden />
                    </IconButton>
                  )}
                </li>
              );
              return n.isNow ? [row, nowRow(`now-${n.checkpoint.id}`, n.depth + 1)] : [row];
            })}
            {tree.nowAtRoot && nowRow("now", 0)}
          </ul>
        )}
      </Card>
      {menu && <RowMenu anchor={menu.anchor} label={menu.node.checkpoint.name} items={items(menu.node)} onClose={() => setMenu(null)} />}
      {active && Dialog && <Dialog device={device} vm={vm} checkpoint={active.ref} onClose={() => setActive(null)} />}
    </div>
  );
}
