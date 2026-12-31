import { useState, type ComponentType } from "react";
import type { Device, Permission } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Alert, Button, SelectField, TextField } from "../../../../../components/ui";
import { ActionDialog, FormDialog } from "../../roles/kit";
import { enumText } from "../core/vmText";
import type { VmDetail, VmRow } from "../types";
import type { VmAction, VmDialogProps } from "../vmRegistry";
import { ClusterSwitchNotes, useClusterSwitch } from "./clusterSwitch";
import { TURN_OFF_TO_CHANGE, macProblem, nicAddBlock, nicChangeBlock, vlanProblem } from "./nicRules";
import { nameProblem, useSwitches } from "./switches";
import { useNetworkChange } from "./useNetworkChange";

export type VmAdapter = VmDetail["adapters"][number];

/** What an adapter dialog gets: the VM, and for Change and Remove the adapter. */
export interface NicDialogProps {
  device: Device;
  vm: VmRow;
  adapter?: VmAdapter;
  onClose: () => void;
}

export interface NicAction {
  key: "add" | "change" | "remove";
  label: string;
  permission: Permission;
  tone?: "danger";
  /** The risk tier: the VM's name typed to confirm. */
  tier: 2;
  /** Whether it works on one adapter (Change, Remove) or makes a new one. */
  needsAdapter: boolean;
  /** Why it cannot be used on this VM now (a state, a generation, a cluster), or null. */
  blocked: (vm: VmRow) => string | null;
  dialog: ComponentType<NicDialogProps>;
}

function Blocked({ title, text, onClose }: { title: string; text: string; onClose: () => void }) {
  return (
    <Dialog open onClose={onClose} title={title} size="sm" footer={<Button variant="primary" onClick={onClose}>Close</Button>}>
      <p className="text-sm">{text}</p>
    </Dialog>
  );
}

/** Add an adapter, connected to a switch or not. */
export function AddNicDialog({ device, vm, onClose }: NicDialogProps) {
  const change = useNetworkChange(device.id);
  const switches = useSwitches(device).data?.data?.switches ?? [];
  const [switchId, setSwitchId] = useState("");
  const [name, setName] = useState("");
  const block = nicAddBlock(vm);
  const problem = name === "" ? null : nameProblem(name);
  return (
    <FormDialog
      title={`Add a network adapter to ${vm.name}`}
      label="Add"
      device={device}
      change={change}
      onClose={onClose}
      valid={block === null && problem === null}
      build={() => ({
        action: "hyperv.vm_nic_add",
        params: { vmId: vm.id, vmName: vm.name, ...(switchId ? { switchId } : {}), ...(name.trim() ? { adapterName: name.trim() } : {}) },
        confirmed: true,
        subject: vm.name,
      })}
    >
      {block && <Alert tone="warn">{block}.</Alert>}
      <SelectField label="Switch" value={switchId} onChange={(e) => setSwitchId(e.target.value)} hint={switchId ? undefined : "The adapter is added without a connection; connect it later."}>
        <option value="">Not connected</option>
        {switches.map((s) => (
          <option key={s.id} value={s.id}>{s.name} ({enumText(s.type).toLowerCase()})</option>
        ))}
      </SelectField>
      <TextField label="Adapter name" placeholder="Network Adapter" value={name} onChange={(e) => setName(e.target.value)} error={problem ?? undefined} autoComplete="off" />
    </FormDialog>
  );
}

const NOT_CONNECTED = "none";

/** Change one adapter: its switch, VLAN, MAC address and the three guards. What is left on "Leave as it is" is not sent. */
export function ChangeNicDialog({ device, vm, adapter, onClose }: NicDialogProps) {
  const change = useNetworkChange(device.id);
  const switches = useSwitches(device).data?.data?.switches ?? [];
  const [connect, setConnect] = useState("");
  const [vlan, setVlan] = useState("");
  const [vlanId, setVlanId] = useState("");
  const [macMode, setMacMode] = useState("");
  const [mac, setMac] = useState("");
  const [guards, setGuards] = useState({ macSpoofing: "", dhcpGuard: "", routerGuard: "" });
  const [protectedNetwork, setProtectedNetwork] = useState("");
  const chosen = switches.find((s) => s.id === connect);
  // A clustered machine can fail over to any node, so the chosen switch is looked for on each.
  const nodes = useClusterSwitch(device, vm.clustered, chosen?.name ?? "");
  const block = nicChangeBlock(vm);
  if (!adapter) return null;
  const running = vm.state !== "off";
  const vlanError = vlan === "access" && vlanId !== "" ? vlanProblem(vlanId) : null;
  const macError = macMode === "static" && mac !== "" ? macProblem(mac) : null;
  const touched = connect !== "" || vlan !== "" || macMode !== "" || protectedNetwork !== "" || Object.values(guards).some((g) => g !== "");
  const complete = (vlan !== "access" || (vlanId !== "" && vlanError === null)) && (macMode !== "static" || (mac !== "" && macError === null));
  const params: Record<string, unknown> = { vmId: vm.id, vmName: vm.name, adapterId: adapter.id };
  if (connect === NOT_CONNECTED) params.disconnect = true;
  else if (connect) params.switchId = connect;
  if (vlan === "untagged") params.vlanMode = "untagged";
  if (vlan === "access") Object.assign(params, { vlanMode: "access", vlanId: Number(vlanId.trim()) });
  if (macMode === "dynamic") params.macMode = "dynamic";
  if (macMode === "static") Object.assign(params, { macMode: "static", mac: mac.trim() });
  for (const [k, v] of Object.entries(guards)) if (v !== "") params[k] = v === "on";
  if (protectedNetwork !== "") params.clusterMonitored = protectedNetwork === "on";
  const guard = (key: keyof typeof guards, label: string, hint: string) => (
    <SelectField label={label} value={guards[key]} onChange={(e) => setGuards({ ...guards, [key]: e.target.value })} hint={hint}>
      <option value="">Leave as it is</option>
      <option value="on">On</option>
      <option value="off">Off</option>
    </SelectField>
  );
  return (
    <FormDialog
      title={`Change ${adapter.name} of ${vm.name}`}
      label="Save"
      device={device}
      change={change}
      onClose={onClose}
      valid={block === null && touched && complete && (!vm.clustered || connect === "" || nodes.ready)}
      build={() => ({ action: "hyperv.vm_nic_set", params, confirmed: true, subject: vm.name })}
    >
      {block && <Alert tone="warn">{block}.</Alert>}
      {vm.clustered ? (
        <>
          <p>Of a clustered virtual machine's adapter, the switch and "Protected network" are changed here. Its other settings are changed in Failover Cluster Manager.</p>
          <SelectField label="Switch" value={connect} onChange={(e) => setConnect(e.target.value)} hint={`Now: ${adapter.connected ? adapter.switchName : "not connected"}. Every node needs a switch of the same name.`}>
            <option value="">Leave as it is</option>
            {switches.map((s) => (
              <option key={s.id} value={s.id}>{s.name} ({enumText(s.type).toLowerCase()})</option>
            ))}
          </SelectField>
          {connect !== "" && <ClusterSwitchNotes check={nodes} name={chosen?.name ?? ""} />}
          {chosen && chosen.type !== "external" && (protectedNetwork === "on" || (protectedNetwork === "" && adapter.clusterMonitored)) && (
            <Alert tone="warn">
              "Protected network" is on and {chosen.name} is not an external switch: the cluster would then refuse a live migration of this virtual machine. Turn "Protected network" off, or use a quick migration.
            </Alert>
          )}
          <SelectField
            label="Protected network"
            value={protectedNetwork}
            onChange={(e) => setProtectedNetwork(e.target.value)}
            hint={`Now: ${adapter.clusterMonitored ? "on" : "off"}. While on, the cluster moves the virtual machine away when this adapter's network is lost, and refuses a live migration to a node where the switch is not external.`}
          >
            <option value="">Leave as it is</option>
            <option value="on">On</option>
            <option value="off">Off</option>
          </SelectField>
        </>
      ) : (
        <>
          <SelectField label="Connection" value={connect} onChange={(e) => setConnect(e.target.value)} hint={`Now: ${adapter.connected ? adapter.switchName : "not connected"}.`}>
            <option value="">Leave as it is</option>
            <option value={NOT_CONNECTED}>Not connected</option>
            {switches.map((s) => (
              <option key={s.id} value={s.id}>{s.name} ({enumText(s.type).toLowerCase()})</option>
            ))}
          </SelectField>
          <div className="grid gap-3 sm:grid-cols-2">
            <SelectField label="VLAN" value={vlan} onChange={(e) => setVlan(e.target.value)} hint={`Now: ${adapter.vlanMode === "access" ? `VLAN ${adapter.vlanId}` : enumText(adapter.vlanMode).toLowerCase()}.`}>
              <option value="">Leave as it is</option>
              <option value="untagged">Untagged</option>
              <option value="access">Access VLAN</option>
            </SelectField>
            {vlan === "access" && (
              <TextField label="VLAN number" inputMode="numeric" value={vlanId} onChange={(e) => setVlanId(e.target.value)} error={vlanError ?? undefined} placeholder="1 to 4094" autoComplete="off" />
            )}
          </div>
          <div className="grid gap-3 sm:grid-cols-2">
            <SelectField
              label="MAC address"
              value={macMode}
              onChange={(e) => setMacMode(e.target.value)}
              hint={running ? `Now: ${adapter.dynamicMac ? "dynamic" : "static"}. ${TURN_OFF_TO_CHANGE}.` : `Now: ${adapter.dynamicMac ? "dynamic" : "static"}.`}
            >
              <option value="">Leave as it is</option>
              <option value="dynamic" disabled={running}>Dynamic</option>
              <option value="static" disabled={running}>Static</option>
            </SelectField>
            {macMode === "static" && (
              <TextField label="Address" value={mac} onChange={(e) => setMac(e.target.value)} error={macError ?? undefined} placeholder="00:15:5D:01:02:03" autoComplete="off" />
            )}
          </div>
          <div className="grid gap-3 sm:grid-cols-3">
            {guard("macSpoofing", "MAC address spoofing", "A guest may send another address.")}
            {guard("dhcpGuard", "DHCP guard", "Drops DHCP server messages from the guest.")}
            {guard("routerGuard", "Router guard", "Drops router advertisements from the guest.")}
          </div>
        </>
      )}
    </FormDialog>
  );
}

/** Remove one adapter. */
export function RemoveNicDialog({ device, vm, adapter, onClose }: NicDialogProps) {
  const change = useNetworkChange(device.id);
  if (!adapter) return null;
  const block = nicAddBlock(vm);
  if (block) return <Blocked title={`Remove ${adapter.name}`} text={`${block}.`} onClose={onClose} />;
  return (
    <ActionDialog
      title={`Remove ${adapter.name} from ${vm.name}?`}
      label="Remove"
      danger
      device={device}
      change={change}
      onClose={onClose}
      op={{ action: "hyperv.vm_nic_remove", params: { vmId: vm.id, vmName: vm.name, adapterId: adapter.id }, confirmed: true, subject: vm.name }}
    >
      The guest loses this network connection{adapter.connected ? ` (switch ${adapter.switchName})` : ""}
      {adapter.mac ? ` and its address ${adapter.mac}` : ""}. Add the adapter again to get it back; a dynamic address is made new.
    </ActionDialog>
  );
}

/** The three adapter actions. The VM menu and the VM's Network card both build their entries from this one list. */
export function nicActions(): readonly NicAction[] {
  return [
    { key: "add", label: "Add network adapter", permission: "hyperv.manage", tier: 2, needsAdapter: false, blocked: nicAddBlock, dialog: AddNicDialog },
    { key: "change", label: "Change", permission: "hyperv.manage", tier: 2, needsAdapter: true, blocked: nicChangeBlock, dialog: ChangeNicDialog },
    { key: "remove", label: "Remove", permission: "hyperv.manage", tone: "danger", tier: 2, needsAdapter: true, blocked: nicAddBlock, dialog: RemoveNicDialog },
  ];
}

/** The entries the VM menu gets: the ones that need no adapter chosen first. (The others are on each adapter of the Network card.) */
export const NIC_VM_ACTIONS: readonly VmAction[] = nicActions()
  .filter((a) => !a.needsAdapter)
  .map((a) => ({
    key: `nic_${a.key}`,
    label: a.label,
    permission: a.permission,
    tier: a.tier,
    order: 60,
    when: (vm: VmRow) => !vm.clustered && !vm.incomplete,
    unavailable: (vm: VmRow) => a.blocked(vm),
    dialog: (p: VmDialogProps) => <a.dialog device={p.device} vm={p.vm} onClose={p.onClose} />,
  }));
