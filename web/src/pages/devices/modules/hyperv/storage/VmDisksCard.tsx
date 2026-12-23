import { useState } from "react";
import { MoreHorizontal } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Button, Card, EmptyState, IconButton, TableWrap } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { RowMenu, type RowMenuItem } from "../../../../../nav/RowMenu";
import { OFFLINE_REASON } from "../core/parts";
import { enumText } from "../core/vmText";
import type { VmDetail } from "../types";
import { diskActions, diskBlock } from "./diskActions";
import type { Disk, DiskAction, DiskTarget } from "./disks";
import { useOffline } from "./offline";
import { AttachDiskFlow, DvdDialog, SetImageFlow } from "./VmDriveDialogs";

/** Why this machine's drives cannot be changed now, or null: Hyper-V changes a drive of a machine that is off or running only. */
export function driveBlock(vm: VmDetail): string | null {
  if (vm.clustered) return "Clustered: managed in Failover Cluster Manager";
  if (vm.incomplete) return "Its creation was interrupted";
  if (vm.busy) return "Hyper-V is working on it";
  if (vm.state !== "off" && vm.state !== "running") return "Turn it on or off first; Hyper-V does not change the drives of a paused or saved machine";
  return null;
}

/** A drive of a VM as the file the actions work on: the VM is its user. */
export function driveTarget(vm: VmDetail, d: VmDetail["disks"][number]): DiskTarget {
  const name = d.path.slice(d.path.lastIndexOf("\\") + 1);
  const v = d.vhd;
  const disk: Disk = {
    id: d.path.toLowerCase(),
    name,
    path: d.path,
    kind: name.toLowerCase().endsWith(".vhd") ? "vhd" : name.toLowerCase().endsWith(".avhdx") ? "avhdx" : "vhdx",
    modified: null,
    fileSizeBytes: v?.fileSizeBytes ?? 0,
    format: v?.format ?? "",
    type: v?.type ?? "",
    sizeBytes: v?.sizeBytes ?? 0,
    minimumSizeBytes: v?.minimumSizeBytes ?? null,
    parentPath: v?.parentPath ?? "",
    attached: true,
    readable: v !== null,
    users: [{ kind: "vm", id: vm.id, name: vm.name }],
    unused: false,
  };
  return { disk, drive: { vm: { id: vm.id, name: vm.name, state: vm.state, generation: vm.generation }, controller: d.controller, number: d.number, location: d.location } };
}

/** The hard drives of a virtual machine, with the same actions the Disks section gives the file, and Attach. */
export function VmDisksCard({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const can = (p: Parameters<typeof canAt>[0]) => canAt(p, at);
  const offline = useOffline(device);
  const [menu, setMenu] = useState<{ target: DiskTarget; anchor: HTMLElement } | null>(null);
  const [active, setActive] = useState<{ action: DiskAction; target: DiskTarget } | null>(null);
  const [attaching, setAttaching] = useState(false);
  const block = driveBlock(vm);
  const items = (target: DiskTarget): RowMenuItem[] =>
    diskActions(target, can).map((a) => {
      // Detach changes the drive; a move takes a paused or saved machine too, but not one that is clustered, half made or busy.
      const stops = a.key === "detach" || (a.key === "move" && (vm.clustered || vm.incomplete || vm.busy));
      const why = block && stops ? block : diskBlock(a, target, offline, OFFLINE_REASON);
      return { key: a.key, label: why ? `${a.label} (${why.toLowerCase().replace(/\.$/, "")})` : a.label, tone: a.tone, disabled: why !== null, onSelect: () => setActive({ action: a, target }) };
    });
  return (
    <Card
      title="Hard drives"
      actions={
        can("hyperv.manage") ? (
          <Button size="sm" disabled={block !== null || offline} title={block ?? (offline ? OFFLINE_REASON : undefined)} onClick={() => setAttaching(true)}>
            Attach a disk
          </Button>
        ) : undefined
      }
      padded={false}
    >
      {vm.disks.length === 0 ? (
        <EmptyState title="No disks" compact>This machine has no hard drive. Attach one to give it a disk.</EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Drive</th>
                <th scope="col">Disk</th>
                <th scope="col" className="hidden sm:table-cell">Size</th>
                <th scope="col"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              {vm.disks.map((d) => {
                const target = driveTarget(vm, d);
                return (
                  <tr key={`${d.controller}-${d.number}-${d.location}`} onContextMenu={(e) => { e.preventDefault(); setMenu({ target, anchor: e.currentTarget }); }}>
                    <td className="whitespace-nowrap">{d.controller.toUpperCase()} {d.number}:{d.location}</td>
                    <td>
                      <div className="break-all font-medium">{d.path || "Empty"}</div>
                      {d.vhd ? <div className="text-xs text-muted">{enumText(d.vhd.type)}, {d.vhd.format.toUpperCase()}{d.vhd.parentPath ? `, parent ${d.vhd.parentPath}` : ""}</div> : d.path ? <div className="text-xs text-danger">Hyper-V cannot read this file.</div> : null}
                    </td>
                    <td className="hidden tabular-nums sm:table-cell">{d.vhd ? `${formatSize(d.vhd.sizeBytes)} (${formatSize(d.vhd.fileSizeBytes)} on disk)` : "—"}</td>
                    <td className="text-right">
                      <IconButton label={`Actions for the disk in ${d.controller.toUpperCase()} ${d.number}:${d.location}`} onClick={(e) => setMenu({ target, anchor: e.currentTarget })}>
                        <MoreHorizontal className="size-4" aria-hidden />
                      </IconButton>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
      {menu && <RowMenu anchor={menu.anchor} label={menu.target.disk.name} items={items(menu.target)} onClose={() => setMenu(null)} />}
      {active && <active.action.dialog device={device} target={active.target} onClose={() => setActive(null)} />}
      {attaching && <AttachDiskFlow device={device} vm={vm} onClose={() => setAttaching(false)} />}
    </Card>
  );
}

/** The DVD drives of a virtual machine: put an image in, or take it out. */
export function VmDvdCard({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const manage = canAt("hyperv.manage", at);
  const offline = useOffline(device);
  const [pick, setPick] = useState<{ number: number; location: number } | "new" | null>(null);
  const [eject, setEject] = useState<{ number: number; location: number } | null>(null);
  const block = driveBlock(vm) ?? (offline ? OFFLINE_REASON : null);
  // A generation 1 machine gets a DVD drive on its IDE controller, only while it is off.
  const addBlock = vm.dvds.length === 0 && vm.generation === 1 && vm.state !== "off" ? "Turn the machine off first: a generation 1 machine gets a DVD drive only while it is off" : null;
  const driveRef = (d: { number: number; location: number }) => ({ number: d.number, location: d.location });
  return (
    <Card title="DVD drives" padded>
      {vm.dvds.length === 0 ? (
        <div className="flex flex-wrap items-center gap-3">
          <p className="text-sm text-muted">This machine has no DVD drive.</p>
          {manage && <Button size="sm" disabled={block !== null || addBlock !== null} title={block ?? addBlock ?? undefined} onClick={() => setPick("new")}>Add a drive with an image</Button>}
        </div>
      ) : (
        <ul className="flex flex-col gap-2">
          {vm.dvds.map((d) => (
            <li key={`${d.number}-${d.location}`} className="flex flex-wrap items-center gap-2 text-sm">
              <span className="whitespace-nowrap font-medium">Drive {d.number}:{d.location}</span>
              <span className="min-w-0 flex-1 break-all text-muted">{d.path || "Empty"}</span>
              {manage && (
                <>
                  <Button size="sm" disabled={block !== null} title={block ?? undefined} onClick={() => setPick(driveRef(d))}>{d.path ? "Change image" : "Choose an image"}</Button>
                  {d.path && <Button size="sm" disabled={block !== null} title={block ?? undefined} onClick={() => setEject(driveRef(d))}>Eject</Button>}
                </>
              )}
            </li>
          ))}
        </ul>
      )}
      {pick !== null && <SetImageFlow device={device} vm={vm} drive={pick === "new" ? undefined : pick} onClose={() => setPick(null)} />}
      {eject && <DvdDialog device={device} vm={vm} drive={eject} path="" onClose={() => setEject(null)} />}
    </Card>
  );
}
