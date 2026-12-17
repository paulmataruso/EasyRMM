import { useRef } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { useList } from "../../../../../api/hooks";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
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
 * Runs one replica action. Its operation ID is made when the dialog opens and a new one after any refusal, so a second click never starts
 * the work twice and a corrected request is a new one (contract section 4). Every replica action is tier 3: the typed confirmation is sent,
 * and the server asks for the step-up.
 */
export function useReplicaRun(device: Device, action: string) {
  const client = useQueryClient();
  const opId = useRef(crypto.randomUUID());
  return useMutation<unknown, Error, { params: Record<string, unknown>; subject: string }>({
    mutationFn: async ({ params, subject }) => {
      const out = await runWinmod<unknown>(device.id, action, { ...params, opId: opId.current }, confirmText(action, subject));
      if (out.failure) throw new Error(refusalText(out.failure));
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
