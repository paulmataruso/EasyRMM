import { useState } from "react";
import { MoreHorizontal } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, EmptyState, IconButton, InlineError, TableWrap, Toolbar } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { useUrlState } from "../../../../../lib/urlState";
import { RowMenu, type RowMenuItem } from "../../../../../nav/RowMenu";
import { FileBrowserDialog } from "../../FileBrowserDialog";
import { SkeletonTable } from "../../skeletons";
import { useWinmodRead } from "../../winmod";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";
import { enumText } from "../core/vmText";
import { CreateDiskDialog } from "./DiskDialogs";
import { diskActions, diskBlock } from "./diskActions";
import { usedBy, type Disk, type DiskAction, type DiskList } from "./disks";

const KIND: Record<string, string> = { vhd: ".vhd", vhdx: ".vhdx", avhdx: "Checkpoint (.avhdx)", iso: "DVD image (.iso)" };

/** The disk files of a folder of the host: what each is, who uses it, and the actions of `diskActions` on each (ADR-0099 section 9). */
export function DisksSection({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const url = useUrlState();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const can = (p: Parameters<typeof canAt>[0]) => canAt(p, at);
  const folder = url.get("folder");
  const [menu, setMenu] = useState<{ disk: Disk; anchor: HTMLElement } | null>(null);
  const [active, setActive] = useState<{ action: DiskAction; disk: Disk } | null>(null);
  const [creating, setCreating] = useState(false);
  const [browsing, setBrowsing] = useState(false);
  const read = useWinmodRead<DiskList>(device.id, "hyperv.vhd_list", folder ? { path: folder } : {});
  const offline = read.data?.offline === true;
  const failure = read.data?.failure ?? null;
  const list = read.data?.data ?? null;
  if (read.isPending && !read.data) return <SkeletonTable title="Disks" columns={5} rows={4} />;

  const items = (disk: Disk): RowMenuItem[] =>
    diskActions({ disk }, can).map((a) => {
      const block = diskBlock(a, { disk }, offline, OFFLINE_REASON);
      return { key: a.key, label: block ? `${a.label} (${block.toLowerCase().replace(/\.$/, "")})` : a.label, tone: a.tone, disabled: block !== null, onSelect: () => setActive({ action: a, disk }) };
    });

  return (
    <div className="flex flex-col gap-3">
      <Toolbar>
        <div className="flex min-w-0 flex-1 flex-col">
          <span className="text-xs text-muted">Folder</span>
          <code className="break-all text-sm">{list?.path ?? folder ?? "…"}</code>
        </div>
        <div className="ml-auto flex flex-wrap items-center gap-2">
          {list && list.parent && list.parent !== list.path && (
            <Button onClick={() => url.set({ folder: list.parent })}>Up</Button>
          )}
          <Button onClick={() => setBrowsing(true)}>Choose folder</Button>
          {can("hyperv.manage") && (
            <Button variant="primary" disabled={offline || !list} title={offline ? OFFLINE_REASON : undefined} onClick={() => setCreating(true)}>
              New disk
            </Button>
          )}
        </div>
      </Toolbar>
      {failure && <InlineError error={new Error(refusalText(failure))} />}
      {list?.truncated && <Alert tone="warn">This folder holds more than 200 disk files. The first 200 are shown; pick a folder with fewer.</Alert>}
      {list && list.items.length === 0 && !failure ? (
        <TableWrap>
          <EmptyState title="No virtual disks in this folder">
            {can("hyperv.manage") ? "Make one with New disk, or choose another folder." : "Choose another folder."}
          </EmptyState>
        </TableWrap>
      ) : list ? (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Name</th>
                <th scope="col">Type</th>
                <th scope="col" className="hidden sm:table-cell">Size</th>
                <th scope="col">Used by</th>
                <th scope="col"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              {list.items.map((d) => {
                const why = usedBy(d.users);
                return (
                  <tr
                    key={d.id}
                    onContextMenu={(e) => {
                      e.preventDefault();
                      setMenu({ disk: d, anchor: e.currentTarget });
                    }}
                  >
                    <td className="font-medium">
                      <div className="break-all">{d.name}</div>
                      {d.parentPath && <div className="break-all text-xs font-normal text-muted">Parent: {d.parentPath}</div>}
                      {!d.readable && d.kind !== "iso" && <div className="text-xs font-normal text-danger">Hyper-V cannot read this file. It may be damaged, or its parent disk may be missing.</div>}
                    </td>
                    <td>
                      {d.type ? `${enumText(d.type)}, ` : ""}
                      {KIND[d.kind] ?? d.kind}
                    </td>
                    <td className="hidden tabular-nums sm:table-cell">
                      {d.kind === "iso" ? formatSize(d.fileSizeBytes) : `${formatSize(d.sizeBytes)}`}
                      {d.kind !== "iso" && d.readable && <div className="text-xs text-muted">{formatSize(d.fileSizeBytes)} on disk</div>}
                    </td>
                    <td>{why ? <span className="text-sm">{why}</span> : <Badge tone="neutral">Unused</Badge>}</td>
                    <td className="text-right">
                      <IconButton label={`Actions for ${d.name}`} onClick={(e) => setMenu({ disk: d, anchor: e.currentTarget })}>
                        <MoreHorizontal className="size-4" aria-hidden />
                      </IconButton>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
          <div className="border-t border-line px-4 py-2 text-xs text-muted">
            {list.items.length} {list.items.length === 1 ? "file" : "files"}. A differencing disk that no machine uses and that is outside the folders of the host&apos;s virtual machines is not found, so its parent can look unused.
            {list.scanTruncated && " The search for such disks stopped at its limit."}
          </div>
        </TableWrap>
      ) : null}
      {menu && <RowMenu anchor={menu.anchor} label={menu.disk.name} items={items(menu.disk)} onClose={() => setMenu(null)} />}
      {active && <active.action.dialog device={device} target={{ disk: active.disk }} onClose={() => setActive(null)} />}
      {creating && list && <CreateDiskDialog device={device} folder={list.path} onClose={() => setCreating(false)} />}
      {browsing && (
        <FileBrowserDialog
          device={device}
          action="hyperv.host_browse"
          title="Choose a folder"
          mode="folder"
          onPick={(p) => {
            url.set({ folder: p });
            setBrowsing(false);
          }}
          onClose={() => setBrowsing(false)}
        />
      )}
    </div>
  );
}
