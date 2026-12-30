import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, Field, InlineError, Input, Segmented, SelectField, Spinner } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { confirmText, readModule, runWinmod, useWinmodRead } from "../../winmod";
import { useWarmTpm } from "../guardian/tpm";
import { CLUSTER_MOVE, CLUSTER_RECEIVE, moveText } from "../migrate/move";
import { MoveProgress, waitReady } from "../migrate/MoveWizard";
import { refusalText } from "../refusals";
import { CLUSTER_REFUSALS } from "./refusals";
import { shortName, usePeerHosts } from "../replica/useReplica";
import { useTransferRun, useVmSize } from "../transfer/useTransfer";
import type { ClusterRole, ClusterStatus } from "./types";

const sleep = (ms: number) => new Promise((r) => window.setTimeout(r, ms));

/** Every Hyper-V read of this computer is read again: a role moved, started or changed. */
function useRefresh(device: Device) {
  const client = useQueryClient();
  return () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") });
}

/** The cluster's own bring-online of a role. It changes nothing but the role's state, so it takes one click. */
export function StartRoleButton({ device, role }: { device: Device; role: ClusterRole }) {
  const toast = useToast();
  const refresh = useRefresh(device);
  const start = useMutation<unknown, Error, void>({
    mutationFn: async () => {
      const out = await runWinmod(device.id, "hyperv.cluster_role_start", { groupId: role.groupId, vmId: role.vmId });
      // A start that failed carries the reason the cluster logged.
      if (out.failure) throw new Error(out.failure.code.startsWith("role_start_") ? out.failure.message : refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSuccess: () => toast.success(`The cluster was asked to start ${role.name}.`),
    onError: (e) => toast.error(e.message),
    onSettled: refresh,
  });
  return (
    <Button size="sm" disabled={!device.online} loading={start.isPending} onClick={() => start.mutate()}>
      Start
    </Button>
  );
}

/** The other nodes of the cluster, each with its computer in EasyRMM or the reason it cannot be moved to. */
function useTargets(device: Device, cluster: ClusterStatus) {
  const peers = usePeerHosts(device);
  return cluster.nodes
    .filter((n) => shortName(n.name) !== shortName(cluster.localNode))
    .map((n) => {
      const found = peers.filter((d) => d.agent !== null && !d.replaced && shortName(d.hostname || d.name) === shortName(n.name));
      const peer = found.length === 1 ? found[0] : undefined;
      const blocked = n.state !== "up" ? `the node is ${n.state}` : found.length > 1 ? "two or more computers have this name" : !peer ? "no EasyRMM agent" : !peer.online ? "its computer is offline" : "";
      return { node: n.name, peer, blocked };
    });
}

/**
 * Move a clustered virtual machine to another node: the node, live or quick, the VM's name typed once, then both nodes' progress and the
 * server's verdict. The server and both nodes check everything again (the cluster, the role's owner, updating runs, the switches, the vTPM).
 */
export function MoveRoleDialog({ device, cluster, role, onClose }: { device: Device; cluster: ClusterStatus; role: ClusterRole; onClose: () => void }) {
  const targets = useTargets(device, cluster);
  const [nodeName, setNodeName] = useState("");
  const target = targets.find((t) => t.node === nodeName && !t.blocked);
  const dest = target?.peer;
  const [type, setType] = useState<"live" | "quick">(role.state === "online" ? "live" : "quick");
  const [typed, setTyped] = useState("");
  const [pair, setPair] = useState<{ recv: string; send: string } | null>(null);
  const [starting, setStarting] = useState("");
  const [startError, setStartError] = useState<Error | null>(null);
  const refresh = useRefresh(device);
  // The server decides from each node's own recent read of the cluster and from this node's read of the TPM: both are asked for now.
  const sourceRead = useWinmodRead<ClusterStatus>(device.id, "hyperv.cluster_status", {}, true, 60);
  // A role stopped as a whole cannot be moved, and its TPM cannot be read: said here, before anything is started.
  const stopped = (sourceRead.data?.data?.roles.find((r) => r.groupId === role.groupId) ?? role).stopped === true;
  const destRead = useWinmodRead<ClusterStatus>(dest?.id ?? "", "hyperv.cluster_status", {}, dest !== undefined, 60);
  useWarmTpm(device.id, dest?.id ?? "", role.vmId, !stopped, false);

  const start = async () => {
    if (!dest) return;
    setStartError(null);
    const ids = pair ?? { recv: crypto.randomUUID(), send: crypto.randomUUID() };
    const what = { groupId: role.groupId, vmId: role.vmId, vmName: role.name, type };
    try {
      setStarting(`Preparing ${dest.name}…`);
      const recv = await runWinmod(dest.id, CLUSTER_RECEIVE, { ...what, peerDeviceId: device.id, pairOpId: ids.send, opId: ids.recv }, confirmText(CLUSTER_RECEIVE, role.name));
      if (recv.failure) throw new Error(moveText(recv.failure));
      if (recv.lost) throw new Error(recv.lost);
      setPair(ids);
      setStarting(`Waiting for ${dest.name} to be ready…`);
      await waitReady(dest.id, device.id, ids.recv);
      setStarting(`Starting the move on ${device.name}…`);
      for (let attempt = 0; ; attempt++) {
        const send = await runWinmod(device.id, CLUSTER_MOVE, { ...what, peerDeviceId: dest.id, pairOpId: ids.recv, opId: ids.send }, confirmText(CLUSTER_MOVE, role.name));
        // The server binds the move only to a receive it read within two minutes at its wait: read it again and try once more.
        if (send.failure?.code === "receive_not_ready" && attempt < 3) {
          await readModule(dest.id, "hyperv.op_status", {}, { maxAgeSeconds: 5 }).catch(() => undefined);
          await sleep(5_000);
          continue;
        }
        if (send.failure) throw new Error(moveText(send.failure));
        if (send.lost) throw new Error(send.lost);
        break;
      }
    } catch (e) {
      setStartError(e as Error);
    } finally {
      setStarting("");
      void refresh();
    }
  };

  if (pair && !starting && !startError) {
    return <MoveProgress cluster device={device} dest={dest} vmName={role.name} pair={pair} onClose={onClose} />;
  }
  const ready = !stopped && dest !== undefined && destRead.data?.data != null && typed.trim() === role.name && !starting;
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Move ${role.name} to another node`}
      size="md"
      footer={
        <>
          <Button onClick={onClose}>Close</Button>
          <Button variant="primary" disabled={!ready} loading={starting !== ""} onClick={() => void start()}>
            Move
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        {stopped && <Alert tone="warn">{CLUSTER_REFUSALS.role_stopped}</Alert>}
        <SelectField label="Move to" value={nodeName} onChange={(e) => setNodeName(e.target.value)} hint={`A node of ${cluster.name} that runs the EasyRMM agent.`}>
          <option value="">Choose a node</option>
          {targets.map((t) => (
            <option key={t.node} value={t.node} disabled={t.blocked !== ""}>
              {t.blocked ? `${t.node} (${t.blocked})` : t.node}
            </option>
          ))}
        </SelectField>
        {role.state === "online" ? (
          <Segmented
            label="How to move"
            options={[
              { value: "live", label: "Live migration" },
              { value: "quick", label: "Quick migration" },
            ]}
            value={type}
            onChange={setType}
          />
        ) : null}
        <p>
          {type === "live"
            ? `${role.name} keeps running while the cluster copies its memory. It can be canceled until the handover.`
            : `${role.name} is saved, moved and started again: it is not available while that happens, and a quick migration is not canceled half-way.`}
        </p>
        {dest && destRead.isPending && <Spinner label={`Reading the cluster on ${dest.name}…`} />}
        <Field label={`Type ${role.name} to confirm`}>
          <Input aria-label="Name of the virtual machine" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        </Field>
        {starting && <Spinner label={starting} />}
        <InlineError error={startError} />
        {startError && pair && <p className="text-xs text-muted">{dest?.name ?? "The other node"} may still wait for the move: its Tasks offer Move now and Cancel the move.</p>}
      </div>
    </Dialog>
  );
}

/** Move a clustered virtual machine's files to a folder on a cluster shared volume. The role stays where it is and the machine keeps running. */
export function RoleStorageDialog({ device, cluster, role, onClose }: { device: Device; cluster: ClusterStatus; role: ClusterRole; onClose: () => void }) {
  const toast = useToast();
  const volumes = cluster.volumes.filter((v) => v.state === "online");
  const [volumeId, setVolumeId] = useState("");
  const [folder, setFolder] = useState(role.name);
  const [typed, setTyped] = useState("");
  const volume = volumes.find((v) => v.id === volumeId);
  const sizeMb = useVmSize(device, role.vmId);
  const run = useTransferRun(device, "hyperv.cluster_vm_move_storage");
  const path = volume ? `${volume.path.replace(/\\+$/, "")}\\${folder.trim()}` : "";
  const ready = !role.stopped && path !== "" && folder.trim() !== "" && typed.trim() === role.name;
  const start = () =>
    run.mutate(
      { params: { groupId: role.groupId, vmId: role.vmId, vmName: role.name, path, sizeMb }, confirm: confirmText("hyperv.cluster_vm_move_storage", role.name) },
      {
        onSuccess: () => {
          toast.success(`Moving the storage of ${role.name}. Follow it in Tasks.`);
          onClose();
        },
      },
    );
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Move the storage of ${role.name}`}
      size="md"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={!ready || run.isPending} loading={run.isPending} onClick={start}>
            Move
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        {role.stopped && <Alert tone="warn">{CLUSTER_REFUSALS.role_stopped}</Alert>}
        <p>The configuration, the disks and the checkpoint files go to a folder on a cluster shared volume that is new or holds no files. The machine keeps running, and stays a role of the cluster.</p>
        <SelectField label="Cluster shared volume" value={volumeId} onChange={(e) => setVolumeId(e.target.value)}>
          <option value="">Choose a volume</option>
          {volumes.map((v) => (
            <option key={v.id} value={v.id}>
              {v.name}
              {v.freeBytes === null ? "" : ` (${formatSize(v.freeBytes)} free)`}
            </option>
          ))}
        </SelectField>
        <Field label="Folder on the volume">
          <Input aria-label="Folder on the volume" value={folder} onChange={(e) => setFolder(e.target.value)} autoComplete="off" />
        </Field>
        {path && <p className="break-all text-xs text-muted">{path}</p>}
        <Field label={`Type ${role.name} to confirm`}>
          <Input aria-label="Name of the virtual machine" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        </Field>
        <Alert tone="info">Follow the move in Tasks. It goes on if the agent restarts.</Alert>
        <InlineError error={run.error} />
      </div>
    </Dialog>
  );
}
