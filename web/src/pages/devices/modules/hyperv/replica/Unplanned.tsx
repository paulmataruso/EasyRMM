import { useState } from "react";
import { Link } from "react-router";
import type { AlertEntry, Device } from "../../../../../api/types";
import { useApi, useList } from "../../../../../api/hooks";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Button, SelectField } from "../../../../../components/ui";
import { formatDateTime, formatRelative } from "../../../../../lib/format";
import { useWinmodRead } from "../../winmod";
import { TPM_STATUS } from "../guardian/tpm";
import type { TpmStatus } from "../guardian/types";
import { ConfirmedDialog } from "../lifecycle/LifecycleDialogs";
import { LIFECYCLE, offered } from "../lifecycle/menu";
import type { HvOperation } from "../tasks/operations";
import type { VmDetail } from "../types";
import { ReplicaConfirm } from "./ReplicaDialogs";
import type { RecoveryPoints } from "./types";
import { peerFor, usePeerHosts, useWarmPeerStatus } from "./useReplica";

// The unplanned failover (ADR-0115 section 6.2, W3-7b): the replica is raised while its primary is down, then completed or rolled back; the old
// primary's copy is turned off and removed by a person before the virtual machine is protected again; and a split brain (both copies live after
// the old primary came back) is shown on both hosts.

interface VmRef {
  id: string;
  name: string;
}

/** The typed acknowledgement of an unplanned failover (ADR-0117's break-glass phrase). */
export const splitBrainPhrase = (vm: string) => `SPLIT-BRAIN ${vm}`;

/** How long the primary's agent must have been silent before the server lets an unplanned failover start (hyperv.PrimaryDownFor). */
const PRIMARY_DOWN_MS = 10 * 60 * 1000;

/** A device's link to a VM's Replication view on its Hyper-V tab. */
export const replicationLink = (deviceId: string, vmId: string) => `/devices/${deviceId}?tab=hyperv&section=machines&vm=${vmId}&view=replication`;

/**
 * Raises the replica while the primary is down. The server lets it start only when the primary's agent has been silent for ten minutes, the
 * server's own read of the primary is not taken, and this host's replica is replicating; the person types SPLIT-BRAIN and the VM's name.
 */
export function UnplannedDialog({ device, vm, primaryServer, onClose }: { device: Device; vm: VmRef; primaryServer: string; onClose: () => void }) {
  const peers = usePeerHosts(device);
  const [peerId, setPeerId] = useState(peerFor(primaryServer, peers)?.id ?? "");
  const [point, setPoint] = useState("");
  const [startVm, setStartVm] = useState(true);
  const peer = peers.find((p) => p.id === peerId) ?? peerFor(primaryServer, peers);
  const chosen = peerId || peer?.id || "";
  // The server decides on this host's own fresh reads: its replication (host-wide) and its replica's TPM. The primary is down, so it is not read.
  useWarmPeerStatus(device.id, true);
  const tpm = useWinmodRead<TpmStatus>(device.id, TPM_STATUS, { vmId: vm.id }, true, 120).data?.data ?? null;
  const cannotOpen = tpm !== null && tpm.needsProtector && tpm.hostCanOpen === false;
  const points = useWinmodRead<RecoveryPoints>(device.id, "hyperv.replica_recovery_points", { vmId: vm.id }).data?.data?.points ?? [];
  const seen = peer?.lastSeenAt ? new Date(peer.lastSeenAt).getTime() : null;
  const recent = seen !== null && Date.now() - seen < PRIMARY_DOWN_MS;
  const phrase = splitBrainPhrase(vm.name);
  const name = peer?.name ?? "the primary";
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_failover_unplanned"
      subject={vm.name}
      ready={chosen !== ""}
      confirmPhrase={phrase}
      acks={[phrase]}
      params={{ vmId: vm.id, vmName: vm.name, peerDeviceId: chosen, startVm, ...(point ? { recoveryPointId: point } : {}) }}
      title={`Fail over ${vm.name} while the primary is down`}
      confirmLabel="Fail over"
      tone="danger"
      toast="Failing over. Follow it in Tasks."
      onClose={onClose}
    >
      <div className="flex flex-col gap-3">
        <Alert tone="danger" title="Only when the primary is really down">
          This raises the replica on this host from the recovery point you choose, without the primary. What the primary wrote after that point is lost. If {name} is in fact running,
          Hyper-V pauses {vm.name} there at its next replication, and two copies exist until you deal with one of them. When {name} answers, use a planned failover instead, which loses
          nothing.
        </Alert>
        <SelectField label="The primary host" value={chosen} onChange={(e) => setPeerId(e.target.value)} hint="The host this virtual machine replicates from.">
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        {peer && (
          <p className="text-sm">
            {peer.name} was last in touch {peer.lastSeenAt ? `${formatRelative(peer.lastSeenAt)} (${formatDateTime(peer.lastSeenAt)})` : "never"}.
          </p>
        )}
        {recent && (
          <Alert tone="warn">
            {name} has been in touch in the last ten minutes, so the server will refuse this. Use a planned failover, or wait until it has been silent for ten minutes.
          </Alert>
        )}
        <SelectField label="Recovery point" value={point} onChange={(e) => setPoint(e.target.value)} hint="The latest loses the least.">
          <option value="">The latest copy</option>
          {points.map((pt) => (
            <option key={pt.id} value={pt.id}>
              {formatDateTime(pt.createdAt)}
            </option>
          ))}
        </SelectField>
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={startVm} onChange={(e) => setStartVm(e.target.checked)} /> Start the virtual machine here
        </label>
        {cannotOpen && <Alert tone="danger">This host cannot open the replica&apos;s TPM, so the server will refuse this: the virtual machine would not start here.</Alert>}
        <p className="text-sm">
          Nothing is final afterwards: check the virtual machine, then complete the failover, or roll it back. Before you protect it again, turn off and remove the old copy on {name}{" "}
          when it is back. Type <strong>{phrase}</strong> to confirm.
        </p>
      </div>
    </ReplicaConfirm>
  );
}

/** Makes a failover final: Hyper-V removes the replica's other recovery points. */
export function CompleteDialog({ device, vm, onClose }: { device: Device; vm: VmRef; onClose: () => void }) {
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_failover_complete"
      subject={vm.name}
      params={{ vmId: vm.id, vmName: vm.name }}
      title={`Complete the failover of ${vm.name}`}
      confirmLabel="Complete the failover"
      tone="danger"
      toast="The failover is complete."
      onClose={onClose}
    >
      <p>
        This makes the failover final and cannot be undone: Hyper-V removes the replica&apos;s other recovery points, and the failover can no longer be rolled back. Complete it once you
        have checked that {vm.name} works on this host.
      </p>
    </ReplicaConfirm>
  );
}

/** Returns a failed-over replica to a waiting one: the VM is turned off here and what it wrote is discarded (S9). */
export function RollbackDialog({ device, vm, onClose }: { device: Device; vm: VmRef; onClose: () => void }) {
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_failover_rollback"
      subject={vm.name}
      params={{ vmId: vm.id, vmName: vm.name }}
      title={`Roll back the failover of ${vm.name}`}
      confirmLabel="Roll back"
      tone="danger"
      toast="The failover is rolled back. The replica waits for the primary again."
      onClose={onClose}
    >
      <p>
        <strong>Hyper-V turns {vm.name} off on this host and discards everything it wrote here since the failover.</strong> The replica then waits for the primary again. Use this when
        the primary is back and its copy is the one to keep.
      </p>
    </ReplicaConfirm>
  );
}

/** Removes the old primary's copy of a VM that was failed over to another host while this one was down: replication, then the VM; its disks stay. */
export function RemoveOldCopyDialog({ device, vm, replicaServer, onClose }: { device: Device; vm: VmRef; replicaServer: string; onClose: () => void }) {
  const peers = usePeerHosts(device);
  const [peerId, setPeerId] = useState(peerFor(replicaServer, peers)?.id ?? "");
  const chosen = peerId || peerFor(replicaServer, peers)?.id || "";
  // The server removes it only when the other host's fresh read shows it holds the VM failed over.
  useWarmPeerStatus(chosen, true);
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.vm_remove_old_copy"
      subject={vm.name}
      ready={chosen !== ""}
      params={{ vmId: vm.id, vmName: vm.name, peerDeviceId: chosen }}
      title={`Remove the old copy of ${vm.name}`}
      confirmLabel="Remove the old copy"
      tone="danger"
      toast="Removing the old copy. Its disks stay; they are listed in Leftovers."
      onClose={onClose}
    >
      <div className="flex flex-col gap-3">
        <p>
          {vm.name} was failed over to the other host while this one was down, so the copy here is out of date. Hyper-V will not protect the virtual machine again while it is registered
          here. This removes its replication and then the virtual machine from Hyper-V. <strong>Its disks are not deleted</strong>: they stay where they are and are listed in Leftovers,
          where only you delete them.
        </p>
        <SelectField label="The host that holds it now" value={chosen} onChange={(e) => setPeerId(e.target.value)}>
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
      </div>
    </ReplicaConfirm>
  );
}

/** On the host that took a VM over: what protecting it again takes, in order. */
export function ProtectAgainCard({ device, vm, primaryServer }: { device: Device; vm: VmRef; primaryServer: string }) {
  const peers = usePeerHosts(device);
  const old = peerFor(primaryServer, peers);
  const name = old?.name ?? (primaryServer || "the old primary");
  return (
    <Alert tone="info" title="Protect it again">
      <ol className="list-decimal space-y-1 pl-5">
        <li>
          On {old ? <Link to={replicationLink(old.id, vm.id)}>{name}</Link> : name}, once it is back: turn its old copy of {vm.name} off, then Remove the old copy (its disks are kept).
        </li>
        <li>On {name}: Allow this host to receive replicas (its Replication section), naming {device.name} as the primary.</li>
        <li>Here: Reverse the replication. The first copy to {name} starts by itself.</li>
      </ol>
    </Alert>
  );
}

/** The split-brain alert's kind (hyperv.AlertSplitBrain). */
export const SPLIT_BRAIN = "hyperv_replica_split_brain";

/** The open split-brain alerts of this host, each with its failover's record. Shown at the top of the Hyper-V tab on both hosts. */
export function SplitBrainBanner({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const may = canAt("alert.view", { organizationId: device.organizationId, siteId: device.siteId });
  const alerts = useList<AlertEntry>(may ? "/alerts" : null, { deviceId: device.id, status: "active", limit: 50 }, { refetchInterval: 60_000 });
  const open = alerts.items.filter((a) => String(a.kind) === SPLIT_BRAIN);
  return (
    <>
      {open.map((a) => (
        <SplitBrainAlert key={a.id} device={device} alert={a} />
      ))}
    </>
  );
}

function SplitBrainAlert({ device, alert }: { device: Device; alert: AlertEntry }) {
  const op = useApi<HvOperation>(`/hyperv/operations/${alert.subject}`).data ?? null;
  const oldHost = op?.peerDeviceIds[0] ?? null;
  let action = null;
  if (op?.vmId && oldHost === device.id) {
    action = <TurnOffHere device={device} vmId={op.vmId} />;
  } else if (op?.vmId && oldHost) {
    action = (
      <p className="mt-2">
        <Link to={replicationLink(oldHost, op.vmId)} className="font-medium underline">
          Turn off the copy on the old primary
        </Link>
      </p>
    );
  }
  return (
    <Alert tone="danger" title={`Two copies of ${alert.subjectLabel} are live`}>
      <p>{alert.detail}</p>
      {action}
    </Alert>
  );
}

/** On the old primary: turn its copy off (wave 1's Turn off, tier 3), then remove it. */
function TurnOffHere({ device, vmId }: { device: Device; vmId: string }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const [dialog, setDialog] = useState<"off" | "remove" | null>(null);
  const vm = useWinmodRead<VmDetail>(device.id, "hyperv.vm_get", { vmId }).data?.data ?? null;
  const replica = useWinmodRead<{ vm: { replicaServer: string } | null }>(device.id, "hyperv.replica_status", { vmId }).data?.data?.vm ?? null;
  const turnOff = LIFECYCLE.find((d) => d.key === "turn_off")!;
  if (!vm) return null;
  const live = offered(turnOff, vm);
  return (
    <div className="mt-2 flex flex-wrap gap-2">
      {live && canAt("hyperv.operate", at) && (
        <Button variant="danger" onClick={() => setDialog("off")}>
          Turn off the copy here...
        </Button>
      )}
      {!live && (vm.state === "off" || vm.state === "saved") && canAt("hyperv.destroy", at) && (
        <Button variant="danger" onClick={() => setDialog("remove")}>
          Remove the old copy...
        </Button>
      )}
      {dialog === "off" && <ConfirmedDialog def={turnOff} device={device} vm={vm} onClose={() => setDialog(null)} />}
      {dialog === "remove" && <RemoveOldCopyDialog device={device} vm={vm} replicaServer={replica?.replicaServer ?? ""} onClose={() => setDialog(null)} />}
    </div>
  );
}
