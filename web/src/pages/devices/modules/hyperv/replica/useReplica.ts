import { useRef } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { useList } from "../../../../../api/hooks";
import { confirmText, readModule, runWinmod, useWinmodRead } from "../../winmod";
import { refusalText } from "../refusals";
import type { ReplicaStatus } from "./types";

/** A VM's replication, or the host's when no VM is named, read on the computer. */
export function useReplicaStatus(device: Device, vmId?: string) {
  return useWinmodRead<ReplicaStatus>(device.id, "hyperv.replica_status", vmId ? { vmId } : {});
}

/**
 * Reads the other host's replication while a dialog that decides on it is open, so that the server has a fresh read of it: a failover is switched
 * over only when the primary really is prepared and off, and a cancel is refused only when the replica host really has switched over (the server
 * never decides these from a record alone). Nothing is shown of it here.
 */
export function useWarmPeerStatus(peerId: string, needed: boolean) {
  useWinmodRead<ReplicaStatus>(peerId, "hyperv.replica_status", {}, needed && peerId !== "", 120);
}

/**
 * The switch-over's refusal texts, pre-empted in the dialog so the operator sees why without a round-trip. They mirror switchOrder's
 * conflicts (server/internal/hyperv/replica_gate.go): the server decides again on its own read, these only spare the round-trip.
 */
export const PRIMARY_UNREADABLE =
  "The primary could not be read just now, so the switch-over was not started. Open its Replication section, wait for it to be read, and switch over again. A failover is never started on a stale copy.";
export const notPreparedText = (mode: string, state: string) =>
  `The primary is not prepared for failover any more (its replication is "${mode}", "${state}"). Prepare it again on the primary host, and wait for it to finish.`;
export const PRIMARY_LIVE =
  "The virtual machine on the primary is not off, so the switch-over was not started: a failover would run two copies at once (split brain). Prepare the primary again on the primary host.";

/**
 * Reads the primary afresh at the moment of confirming a switch-over and returns why the switch-over must not start, or null when it may. This is
 * an ADVISORY pre-check only: it spares the operator a round-trip by showing the refusal in the dialog before the job is started. It is NOT the
 * load-bearing check. Under ADR-0117 the server takes its OWN fresh read of the primary as part of the switch-over and refuses unless that read
 * settles and shows a prepared, powered-off primary, so the gate never rests on a client-provided reading. Mirrors switchOrder; `peerId` is the old
 * primary host, `vmId` the virtual machine. The read is host-wide (params `{}`, the server's params_hash='' snapshot), matching what the server reads.
 */
export async function checkPrimaryPrepared(peerId: string, vmId: string): Promise<string | null> {
  let out;
  try {
    out = await readModule<ReplicaStatus>(peerId, "hyperv.replica_status", {}, { maxAgeSeconds: 5 });
  } catch {
    return PRIMARY_UNREADABLE;
  }
  // A fresh reading is required: offline, lost, a read that failed, or no data all leave the primary's real state unknown.
  if (out.offline || out.lost || out.failure || !out.data) return PRIMARY_UNREADABLE;
  const seen = out.data.host?.vms.find((v) => v.id === vmId);
  if (!seen) return PRIMARY_UNREADABLE;
  if (seen.mode !== "primary" || seen.state !== "prepared_for_failover") return notPreparedText(seen.mode, seen.state);
  if (seen.power !== "off") return PRIMARY_LIVE;
  return null;
}

/** A refusal of the host, with its code, for a dialog that asks something more when it sees one. */
export class ReplicaRefusal extends Error {
  constructor(
    readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

/** The replica actions that start an operation: only these take an operation ID, and the server refuses one on any other. */
const OPERATIONS = new Set(["hyperv.replica_configure_host", "hyperv.replica_unconfigure_host", "hyperv.replica_enable", "hyperv.replica_failover_planned", "hyperv.replica_reverse", "hyperv.replica_failover_unplanned"]);

/**
 * Runs one replica action. An operation's ID is made when the dialog opens and a new one after any refusal, so a second click never starts
 * the work twice and a corrected request is a new one (contract section 4). The typed confirmation is sent with the subject (a tier 1 action,
 * which asks for none, is run without one), and the server asks for the step-up of a tier 3 action.
 */
export function useReplicaRun(device: Device, action: string) {
  const client = useQueryClient();
  const opId = useRef(crypto.randomUUID());
  return useMutation<unknown, Error, { params: Record<string, unknown>; subject?: string; acks?: string[] }>({
    mutationFn: async ({ params, subject, acks }) => {
      const sent = OPERATIONS.has(action) ? { ...params, opId: opId.current } : params;
      const out = await runWinmod<unknown>(device.id, action, sent, subject === undefined ? undefined : confirmText(action, subject), acks);
      // The host's own sentence names the virtual machines in the way; the table's cannot.
      if (out.failure) throw new ReplicaRefusal(out.failure.code, out.failure.code === "replica_vms_receiving" ? out.failure.message : refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onError: () => {
      opId.current = crypto.randomUUID();
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}

/** The other Windows computers of the organization: a replica goes to one of them. The server checks that it is a Hyper-V host. */
export function usePeerHosts(device: Device): Device[] {
  const list = useList<Device>("/devices", { organizationId: device.organizationId, limit: 200 });
  return list.items.filter((d) => d.id !== device.id && d.platform === "windows");
}

/** The name of a server (short or full) as its first label, lower case, to match a server name with a computer. */
export function shortName(name: string): string {
  return name.split(".")[0]!.toLowerCase();
}

/** The computer whose name is this server's, when there is one. */
export function peerFor(server: string, peers: Device[]): Device | undefined {
  if (!server) return undefined;
  return peers.find((p) => shortName(p.name) === shortName(server));
}
