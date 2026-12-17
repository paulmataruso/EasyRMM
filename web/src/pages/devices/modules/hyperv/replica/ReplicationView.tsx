import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card, type Tone } from "../../../../../components/ui";
import { enumText } from "../core/vmText";
import type { VmDetail } from "../types";
import { EnableDialog, Fact, PlannedDialog, RemoveDialog, ReverseDialog, TestDialog } from "./ReplicaDialogs";
import { UNENCRYPTED_WARNING, type ReplicaTableAction, type ReplicaVmStatus } from "./types";
import { useReplicaStatus } from "./useReplica";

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
  reverse: { label: "Reverse the replication...", permission: "hyperv.destroy", danger: true },
  remove: { label: "Remove the replication...", permission: "hyperv.destroy", danger: true },
};

/** The order the buttons are shown in. */
export const BUTTON_ORDER: ReplicaTableAction[] = ["enable", "failover_test_start", "failover_test_stop", "failover_prepare", "failover_cancel", "failover_switch", "reverse", "remove"];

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
  const [open, setOpen] = useState<ReplicaTableAction | null>(null);
  const status: ReplicaVmStatus | null = read.data?.data?.vm ?? null;
  const offline = read.data?.offline === true;
  const blocked = vm.clustered ? "This virtual machine is clustered. Manage its replication in Failover Cluster Manager." : offline ? "This computer is not checking in." : null;
  const ref = { id: vm.id, name: vm.name };
  const close = () => setOpen(null);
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
      {blocked && <Alert tone="info">{blocked}</Alert>}
      {status !== null && (
        <div className="flex flex-wrap gap-2" role="group" aria-label="Replication actions">
          {BUTTON_ORDER.filter((a) => status.allowed.includes(a) && canAt(BUTTONS[a].permission, at)).map((a) => (
            <Button key={a} variant={BUTTONS[a].danger ? "danger" : "secondary"} disabled={blocked !== null} onClick={() => setOpen(a)}>
              {BUTTONS[a].label}
            </Button>
          ))}
          {status.allowed.length === 0 && <p className="text-sm text-muted">Nothing can be done with this replication in its present state.</p>}
        </div>
      )}
      {open === "enable" && <EnableDialog device={device} vm={ref} onClose={close} />}
      {(open === "failover_test_start" || open === "failover_test_stop") && <TestDialog device={device} vm={ref} stop={open === "failover_test_stop"} onClose={close} />}
      {(open === "failover_prepare" || open === "failover_cancel") && <PlannedDialog device={device} vm={ref} cancel={open === "failover_cancel"} onClose={close} />}
      {(open === "failover_switch" || open === "reverse") && <ReverseDialog device={device} vm={ref} switchOver={open === "failover_switch"} primaryServer={status?.primaryServer ?? ""} onClose={close} />}
      {open === "remove" && <RemoveDialog device={device} vm={ref} onClose={close} />}
    </div>
  );
}
