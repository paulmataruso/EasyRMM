import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card, type Tone } from "../../../../../components/ui";
import { useToast } from "../../../../../components/Toast";
import { formatDateTime } from "../../../../../lib/format";
import { useWinmodRead } from "../../winmod";
import { enumText } from "../core/vmText";
import type { VmDetail } from "../types";
import { EnableDialog, Fact, PlannedDialog, RemoveDialog, ResyncDialog, ReverseDialog, SuspendDialog, TestDialog } from "./ReplicaDialogs";
import { UNENCRYPTED_WARNING, type RecoveryPoints, type ReplicaTableAction, type ReplicaVmStatus } from "./types";
import { CompleteDialog, ProtectAgainCard, RemoveOldCopyDialog, RollbackDialog, UnplannedDialog } from "./Unplanned";
import { useReplicaRun, useReplicaStatus } from "./useReplica";

/** The colour of a replication's health. */
export function healthTone(health: string): Tone {
  if (health === "normal") return "ok";
  if (health === "warning") return "warn";
  if (health === "critical") return "danger";
  return "neutral";
}

/** What each table action is called on a button, and the permission it needs. */
export const BUTTONS: Record<ReplicaTableAction, { label: string; permission: "hyperv.manage" | "hyperv.destroy"; danger?: boolean }> = {
  enable: { label: "Turn on replication...", permission: "hyperv.manage" },
  failover_test_start: { label: "Test the replica...", permission: "hyperv.manage" },
  failover_test_stop: { label: "End the test...", permission: "hyperv.manage" },
  failover_prepare: { label: "Planned failover, part 1...", permission: "hyperv.destroy", danger: true },
  failover_cancel: { label: "Cancel the failover...", permission: "hyperv.destroy" },
  failover_switch: { label: "Planned failover, part 2...", permission: "hyperv.destroy", danger: true },
  failover_unplanned: { label: "Fail over, the primary is down...", permission: "hyperv.destroy", danger: true },
  failover_complete: { label: "Complete the failover...", permission: "hyperv.destroy", danger: true },
  failover_rollback: { label: "Roll back the failover...", permission: "hyperv.destroy", danger: true },
  reverse: { label: "Reverse the replication...", permission: "hyperv.destroy", danger: true },
  suspend: { label: "Suspend...", permission: "hyperv.manage" },
  resume: { label: "Resume", permission: "hyperv.manage" },
  resync: { label: "Resynchronize...", permission: "hyperv.manage" },
  remove: { label: "Remove the replication...", permission: "hyperv.destroy", danger: true },
};

/** The order the buttons are shown in. */
export const BUTTON_ORDER: ReplicaTableAction[] = [
  "enable",
  "failover_test_start",
  "failover_test_stop",
  "failover_prepare",
  "failover_cancel",
  "failover_switch",
  "failover_unplanned",
  "failover_complete",
  "failover_rollback",
  "reverse",
  "suspend",
  "resume",
  "resync",
  "remove",
];

function ago(iso: string): string {
  if (!iso) return "not yet";
  const t = new Date(iso).getTime();
  if (Number.isNaN(t)) return iso;
  const s = Math.max(0, Math.round((Date.now() - t) / 1000));
  if (s < 90) return `${s} seconds ago`;
  if (s < 5400) return `${Math.round(s / 60)} minutes ago`;
  return `${Math.round(s / 3600)} hours ago`;
}

/** A VM's Replication view: its health and what it replicates to, and exactly the buttons its real state allows, which the computer says. */
export function ReplicationView({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const read = useReplicaStatus(device, vm.id);
  const [open, setOpen] = useState<ReplicaTableAction | "old_copy" | null>(null);
  const status: ReplicaVmStatus | null = read.data?.data?.vm ?? null;
  const offline = read.data?.offline === true;
  const resume = useReplicaRun(device, "hyperv.replica_resume");
  const toast = useToast();
  const blocked = vm.clustered ? "This virtual machine is clustered. Manage its replication in Failover Cluster Manager." : offline ? "This computer is not checking in." : null;
  const ref = { id: vm.id, name: vm.name };
  const close = () => setOpen(null);
  // A primary in error that is off may be the old copy of a VM another host failed over while this one was down: the server removes it only when
  // that host's read shows it holds the VM failed over.
  const oldCopy = status?.mode === "primary" && status.state === "error" && (vm.state === "off" || vm.state === "saved") && canAt("hyperv.destroy", at);
  // Resume changes nothing that can be lost, so it needs no confirmation.
  const start = (a: ReplicaTableAction) => {
    if (a !== "resume") {
      setOpen(a);
      return;
    }
    resume.mutate({ params: { vmId: vm.id, vmName: vm.name } }, { onSuccess: () => toast.success("The replication is resumed."), onError: (e) => toast.error(e.message) });
  };
  return (
    <div className="flex flex-col gap-4">
      {status === null ? (
        <Card title="Replication">
          <p className="text-sm text-muted">{read.isError ? "The replication could not be read." : "Reading the replication from the computer..."}</p>
        </Card>
      ) : (
        <Card
          title="Replication"
          actions={
            <Badge tone={healthTone(status.health)} title="The health Hyper-V reports">
              {status.mode === "none" ? "Not replicated" : `Health ${enumText(status.health).toLowerCase()}`}
            </Badge>
          }
        >
          {status.mode === "none" ? (
            <p className="text-sm text-muted">This virtual machine is not replicated.</p>
          ) : (
            <dl className="grid grid-cols-1 gap-3 sm:grid-cols-3">
              <Fact label="This computer is the">{status.mode === "primary" ? "Primary" : status.mode === "replica" ? "Replica" : enumText(status.mode)}</Fact>
              <Fact label="State">{enumText(status.state)}</Fact>
              <Fact label="Last copy">{ago(status.lastReplication)}</Fact>
              <Fact label="Primary server">{status.primaryServer || "—"}</Fact>
              <Fact label="Replica server">{status.replicaServer ? `${status.replicaServer}:${status.replicaPort}` : "—"}</Fact>
              <Fact label="Changes are sent">{status.frequencySeconds ? `every ${status.frequencySeconds >= 60 ? `${status.frequencySeconds / 60} minutes` : `${status.frequencySeconds} seconds`}` : "—"}</Fact>
              <Fact label="Missed copies">{status.missedCycles}</Fact>
              <Fact label="Waiting to be sent">{status.pendingBytes > 0 ? `${Math.ceil(status.pendingBytes / 2 ** 20)} MiB` : "nothing"}</Fact>
            </dl>
          )}
        </Card>
      )}
      {status?.unencrypted && (
        <Alert tone="warn" title="Not encrypted on the network">
          {UNENCRYPTED_WARNING} Certificate-based replication is a later wave.
        </Alert>
      )}
      {status && (status.risks ?? []).length > 0 && status.mode !== "replica" && (
        <Alert tone="warn" title="This copy may not start on the other host">
          {status.risks.includes("vtpm") || status.risks.includes("shielded")
            ? "This virtual machine has a virtual TPM or is shielded: its key protector belongs to this host, so the replica may not start on the other host. "
            : ""}
          {status.risks.includes("secure_boot") ? "It uses Secure Boot: check that the other host can start it. " : ""}
          Test the replica (Test the replica) before relying on it.
        </Alert>
      )}
      {status?.protection.protected && (
        <Alert tone="info">
          This virtual machine&apos;s configuration{status.protection.reasons.includes("vtpm") ? " and virtual TPM" : ""} are protected: removing a replication never deletes them, and no leftover
          clean-up touches them.
        </Alert>
      )}
      {status?.mode === "replica" && <RecoveryPointsCard device={device} vmId={vm.id} />}
      {status?.mode === "replica" && status.state.startsWith("failed_over") && <ProtectAgainCard device={device} vm={ref} primaryServer={status.primaryServer} />}
      {blocked && <Alert tone="info">{blocked}</Alert>}
      {status !== null && (
        <div className="flex flex-wrap gap-2" role="group" aria-label="Replication actions">
          {BUTTON_ORDER.filter((a) => status.allowed.includes(a) && canAt(BUTTONS[a].permission, at)).map((a) => (
            <Button key={a} variant={BUTTONS[a].danger ? "danger" : "secondary"} disabled={blocked !== null || (a === "resume" && resume.isPending)} onClick={() => start(a)}>
              {BUTTONS[a].label}
            </Button>
          ))}
          {oldCopy && (
            <Button variant="danger" disabled={blocked !== null} onClick={() => setOpen("old_copy")}>
              Remove the old copy...
            </Button>
          )}
          {status.allowed.length === 0 && !oldCopy && <p className="text-sm text-muted">Nothing can be done with this replication in its present state.</p>}
        </div>
      )}
      {open === "suspend" && <SuspendDialog device={device} vm={ref} onClose={close} />}
      {open === "resync" && <ResyncDialog device={device} vm={ref} onClose={close} />}
      {open === "enable" && <EnableDialog device={device} vm={ref} onClose={close} />}
      {(open === "failover_test_start" || open === "failover_test_stop") && <TestDialog device={device} vm={ref} stop={open === "failover_test_stop"} onClose={close} />}
      {(open === "failover_prepare" || open === "failover_cancel") && <PlannedDialog device={device} vm={ref} cancel={open === "failover_cancel"} onClose={close} />}
      {(open === "failover_switch" || open === "reverse") && <ReverseDialog device={device} vm={ref} switchOver={open === "failover_switch"} primaryServer={status?.primaryServer ?? ""} onClose={close} />}
      {open === "remove" && <RemoveDialog device={device} vm={ref} onClose={close} />}
      {open === "failover_unplanned" && <UnplannedDialog device={device} vm={ref} primaryServer={status?.primaryServer ?? ""} onClose={close} />}
      {open === "failover_complete" && <CompleteDialog device={device} vm={ref} onClose={close} />}
      {open === "failover_rollback" && <RollbackDialog device={device} vm={ref} onClose={close} />}
      {open === "old_copy" && <RemoveOldCopyDialog device={device} vm={ref} replicaServer={status?.replicaServer ?? ""} onClose={close} />}
    </div>
  );
}

const POINT_TYPES: Record<string, string> = { replica: "Standard", app_consistent_replica: "Application consistent", synced_replica: "Synchronized" };

/** The points a replica holds, which a failover could start from. */
function RecoveryPointsCard({ device, vmId }: { device: Device; vmId: string }) {
  const read = useWinmodRead<RecoveryPoints>(device.id, "hyperv.replica_recovery_points", { vmId });
  const data = read.data?.data ?? null;
  return (
    <Card title="Recovery points">
      {data === null ? (
        <p className="text-sm text-muted">{read.isError || read.data?.failure ? "The recovery points could not be read." : "Reading the recovery points from the computer..."}</p>
      ) : (data.points ?? []).length === 0 ? (
        <p className="text-sm text-muted">The replica holds only its latest copy.</p>
      ) : (
        <table className="w-full text-sm">
          <thead>
            <tr className="text-left text-xs text-muted">
              <th className="py-1 pr-3 font-medium">Taken</th>
              <th className="py-1 font-medium">Kind</th>
            </tr>
          </thead>
          <tbody>
            {(data.points ?? []).map((pt) => (
              <tr key={pt.id} className="border-t border-line">
                <td className="py-1.5 pr-3">{formatDateTime(pt.createdAt)}</td>
                <td className="py-1.5">{POINT_TYPES[pt.type] ?? enumText(pt.type)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
      {data?.truncated && <p className="pt-2 text-xs text-muted">Only the newest 100 are shown.</p>}
    </Card>
  );
}
