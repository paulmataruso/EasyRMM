import type { Device } from "../../../../../api/types";
import { Alert, Badge, Card, EmptyState, KeyValueList, TableWrap } from "../../../../../components/ui";
import { Link } from "react-router";
import { useAuth } from "../../../../../auth/AuthContext";
import { formatDuration, formatSize } from "../../../../../lib/format";
import { useHostGuests, linkLabel } from "../links/links";
import type { VmDetail } from "../types";
import { enumText } from "./vmText";

const yes = (v: boolean) => (v ? "On" : "Off");

/** A VM's summary: its settings, disks, adapters and integration services, as the host reported them. */
export function Summary({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const guests = useHostGuests(device.id, canAt("hyperv.view", { organizationId: device.organizationId, siteId: device.siteId }));
  const link = guests.data?.items.find((l) => l.vmId === vm.id);
  const p = vm.processor;
  const m = vm.memory;
  return (
    <div className="flex flex-col gap-4">
      {vm.job && (
        <Alert tone="info" title="Hyper-V is working on this virtual machine">
          {vm.job.type || "A task"}: {vm.job.percent}%. Follow it in Tasks.
        </Alert>
      )}
      <div className="grid gap-4 lg:grid-cols-2">
        <Card title="General">
          <KeyValueList
            items={[
              ["Generation", `${vm.generation} (configuration version ${vm.version})`],
              ["Uptime", vm.state === "running" ? formatDuration(vm.uptimeSeconds) : "—"],
              ["Heartbeat", enumText(vm.heartbeat)],
              ["Automatic start", `${enumText(vm.autoStartAction)}${vm.autoStartDelay ? `, after ${vm.autoStartDelay} s` : ""}`],
              ["Automatic stop", enumText(vm.autoStopAction)],
              ["Checkpoint type", enumText(vm.checkpointType)],
              ["Checkpoints", String(vm.checkpointCount)],
              ["Folder", vm.path || "—"],
              ["Notes", vm.notes || "—"],
              ["BIOS serial", vm.biosSerial || "—"],
              [
                "EasyRMM device",
                link?.linkState === "linked" && link.guest ? (
                  <Link key="g" to={`/devices/${link.guest.id}`} className="text-accent hover:underline">{link.guest.name}</Link>
                ) : (
                  <span key="g" className="text-muted">{link ? linkLabel(link) : "—"}</span>
                ),
              ],
            ]}
          />
        </Card>
        <Card title="Processor, memory and security">
          <KeyValueList
            items={[
              ["Processors", p ? `${p.count} (${p.reserve}% reserved, ${p.maximum}% at most, weight ${p.weight})` : "—"],
              ["Memory", m ? (m.dynamic ? `Dynamic: ${formatSize(m.minimum)} to ${formatSize(m.maximum)}, starts at ${formatSize(m.startup)}` : `${formatSize(m.startup)}, fixed`) : "—"],
              ["In use now", vm.state === "running" ? `${formatSize(vm.memoryAssigned)} assigned, ${formatSize(vm.memoryDemand)} wanted` : "—"],
              ["Secure Boot", vm.firmware ? (vm.generation === 2 ? `${yes(vm.firmware.secureBoot)}${vm.firmware.template ? ` (${vm.firmware.template})` : ""}` : "Not on a generation 1 machine") : "—"],
              ["Boot order", vm.firmware?.bootOrder.map(enumText).join(", ") || "—"],
              ["Virtual TPM", yes(vm.security.tpm)],
              ["Shielded", vm.shielded ? "Yes (EasyRMM does not change it)" : "No"],
              ["Replication", `${enumText(vm.replication.state)}, health ${enumText(vm.replication.health).toLowerCase()}`],
              ["Resource metering", yes(vm.metering)],
            ]}
          />
        </Card>
      </div>
      <Card title="Disks" padded={false}>
        {vm.disks.length === 0 && vm.dvds.length === 0 ? (
          <EmptyState compact title="No disks">This virtual machine has no hard disk or DVD drive.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Drive</th>
                  <th scope="col">File</th>
                  <th scope="col" className="hidden sm:table-cell">Type</th>
                  <th scope="col" className="hidden md:table-cell">Size</th>
                </tr>
              </thead>
              <tbody>
                {vm.disks.map((d) => (
                  <tr key={`${d.controller}-${d.number}-${d.location}`}>
                    <td>{enumText(d.controller)} {d.number}:{d.location}</td>
                    <td className="break-all">
                      {d.path}
                      {d.vhd?.parentPath && <div className="text-xs text-muted">Parent: {d.vhd.parentPath}</div>}
                    </td>
                    <td className="hidden sm:table-cell">{d.vhd ? `${d.vhd.format.toUpperCase()} ${enumText(d.vhd.type).toLowerCase()}` : "—"}</td>
                    <td className="hidden md:table-cell">{d.vhd ? `${formatSize(d.vhd.fileSizeBytes)} of ${formatSize(d.vhd.sizeBytes)}` : "—"}</td>
                  </tr>
                ))}
                {vm.dvds.map((d) => (
                  <tr key={`dvd-${d.number}-${d.location}`}>
                    <td>DVD {d.number}:{d.location}</td>
                    <td className="break-all">{d.path || "Empty"}</td>
                    <td className="hidden sm:table-cell">DVD</td>
                    <td className="hidden md:table-cell">—</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <Card title="Network adapters" padded={false}>
        {vm.adapters.length === 0 ? (
          <EmptyState compact title="No network adapters">This virtual machine is not connected to any network.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Adapter</th>
                  <th scope="col">Switch</th>
                  <th scope="col" className="hidden sm:table-cell">MAC</th>
                  <th scope="col" className="hidden md:table-cell">VLAN</th>
                  <th scope="col" className="hidden lg:table-cell">Addresses</th>
                </tr>
              </thead>
              <tbody>
                {vm.adapters.map((a) => (
                  <tr key={a.id}>
                    <td>{a.name}</td>
                    <td>{a.connected ? a.switchName : <Badge>Not connected</Badge>}</td>
                    <td className="hidden sm:table-cell font-mono text-xs">{a.mac || (a.dynamicMac ? "Dynamic" : "—")}</td>
                    <td className="hidden md:table-cell">{a.vlanMode === "access" ? `VLAN ${a.vlanId}` : enumText(a.vlanMode)}</td>
                    <td className="hidden lg:table-cell">{a.ips.join(", ") || "—"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <Card title="Integration services" padded={false}>
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Service</th>
                <th scope="col">Enabled</th>
                <th scope="col">Status</th>
              </tr>
            </thead>
            <tbody>
              {vm.integrationServices.map((s) => (
                <tr key={s.id}>
                  <td>{s.name}</td>
                  <td><Badge tone={s.enabled ? "ok" : "neutral"}>{s.enabled ? "Enabled" : "Disabled"}</Badge></td>
                  <td>{vm.state === "running" ? enumText(s.status) : "—"}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      </Card>
    </div>
  );
}
