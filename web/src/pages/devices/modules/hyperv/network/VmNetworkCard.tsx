import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Badge, Button, Card, EmptyState, TableWrap } from "../../../../../components/ui";
import { OFFLINE_REASON } from "../core/parts";
import { enumText } from "../core/vmText";
import type { VmDetail } from "../types";
import { nicActions, type NicAction, type VmAdapter } from "./nicActions";
import { useSwitches } from "./switches";

const ACTIONS = nicActions();

/** The Network card of a VM's Settings view: its adapters, and Add, Change and Remove for them. */
export function VmNetworkCard({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const offline = useSwitches(device).data?.offline === true;
  const [open, setOpen] = useState<{ action: NicAction; adapter?: VmAdapter } | null>(null);
  const allowed = ACTIONS.filter((a) => canAt(a.permission, at));
  const add = allowed.find((a) => !a.needsAdapter);
  const perAdapter = allowed.filter((a) => a.needsAdapter);
  // A tier 2 action waits for a computer that checks in; the VM's own rules say what else is in the way.
  const why = (a: NicAction): string | null => (offline ? OFFLINE_REASON : a.blocked(vm));
  const addBlock = add ? why(add) : null;
  return (
    <Card
      title="Network"
      padded={false}
      actions={
        add && (
          <Button size="sm" disabled={addBlock !== null} title={addBlock ?? undefined} onClick={() => setOpen({ action: add })}>
            {add.label}
          </Button>
        )
      }
    >
      {vm.adapters.length === 0 ? (
        <EmptyState compact title="No network adapters">{add ? "Add one to connect this virtual machine to a switch." : "This virtual machine is not connected to any network."}</EmptyState>
      ) : (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Adapter</th>
                <th scope="col">Switch</th>
                <th scope="col" className="hidden sm:table-cell">MAC address</th>
                <th scope="col" className="hidden md:table-cell">VLAN</th>
                <th scope="col"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              {vm.adapters.map((a) => (
                <tr key={a.id}>
                  <td className="font-medium">{a.name}</td>
                  <td>{a.connected ? a.switchName : <Badge>Not connected</Badge>}</td>
                  <td className="hidden sm:table-cell font-mono text-xs">{a.mac || "—"}{a.dynamicMac ? <span className="font-sans text-muted"> (dynamic)</span> : ""}</td>
                  <td className="hidden md:table-cell">{a.vlanMode === "access" ? `VLAN ${a.vlanId}` : enumText(a.vlanMode)}</td>
                  <td className="text-right">
                    <div className="flex justify-end gap-1">
                      {perAdapter.map((p) => {
                        const block = why(p);
                        return (
                          <Button key={p.key} size="sm" variant={p.tone === "danger" ? "danger-ghost" : "ghost"} disabled={block !== null} title={block ?? undefined} aria-label={`${p.label} ${a.name}`} onClick={() => setOpen({ action: p, adapter: a })}>
                            {p.label}
                          </Button>
                        );
                      })}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {open && <open.action.dialog device={device} vm={vm} adapter={open.adapter} onClose={() => setOpen(null)} />}
    </Card>
  );
}
