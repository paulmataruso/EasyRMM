import { useQueries } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { Alert, Spinner } from "../../../../../components/ui";
import { readModule, useWinmodRead } from "../../winmod";
import type { ClusterStatus } from "../cluster/types";
import { shortName, usePeerHosts } from "../replica/useReplica";
import type { HvSwitchList } from "./switches";

export interface ClusterSwitchState {
  /** Every node was read and each has the switch. */
  ready: boolean;
  missing: string[];
  unread: string[];
  loading: boolean;
}

/**
 * Whether every node of the cluster has a switch of this name (ADR-0115 section 7). It reads the cluster from this node, and the cluster
 * and the switches from the computer of each other node; the server decides again from those same reads.
 */
export function useClusterSwitch(device: Device, enabled: boolean, name: string): ClusterSwitchState {
  const own = useWinmodRead<ClusterStatus>(device.id, "hyperv.cluster_status", {}, enabled, 60);
  const peers = usePeerHosts(device);
  const cluster = own.data?.data;
  const nodes = (cluster?.nodes ?? []).filter((n) => shortName(n.name) !== shortName(cluster?.localNode ?? ""));
  const found = nodes.map((n) => peers.filter((d) => d.agent !== null && !d.replaced && shortName(d.hostname || d.name) === shortName(n.name)));
  const ids = found.map((f) => (f.length === 1 ? f[0]!.id : ""));
  const reads = useQueries({
    queries: ids.flatMap((id) =>
      ["hyperv.cluster_status", "hyperv.switch_list"].map((action) => ({
        queryKey: ["winmod", id, action, {}],
        queryFn: ({ signal }: { signal: AbortSignal }) => readModule<unknown>(id, action, {}, { signal, maxAgeSeconds: 60 }),
        enabled: enabled && id !== "",
        retry: false,
      })),
    ),
  });
  const missing: string[] = [];
  const unread: string[] = [];
  let loading = own.isPending && enabled;
  nodes.forEach((n, i) => {
    const status = reads[i * 2];
    const list = reads[i * 2 + 1];
    const switches = (list?.data?.data as HvSwitchList | undefined | null)?.switches;
    if (ids[i] !== "" && (status?.isPending || list?.isPending)) loading = true;
    else if (ids[i] === "" || !status?.data?.data || !switches) unread.push(n.name);
    else if (name !== "" && !switches.some((s) => s.name === name)) missing.push(n.name);
  });
  return { ready: cluster?.state === "ok" && !loading && missing.length === 0 && unread.length === 0, missing, unread, loading };
}

/** What to do about nodes that lack the switch, or could not be asked. */
export function ClusterSwitchNotes({ check, name }: { check: ClusterSwitchState; name: string }) {
  if (check.loading) return <Spinner label="Reading the switches of every node…" />;
  return (
    <>
      {check.missing.length > 0 && (
        <Alert tone="warn">
          {check.missing.join(", ")} {check.missing.length === 1 ? "has" : "have"} no switch named {name}, so the virtual machine could not fail over there. Create it on{" "}
          {check.missing.length === 1 ? "that node" : "those nodes"} with the same name (their Switches section), or choose a switch every node has.
        </Alert>
      )}
      {check.unread.length > 0 && (
        <Alert tone="warn">The switches of {check.unread.join(", ")} cannot be read. Each node needs the EasyRMM agent and must be online.</Alert>
      )}
    </>
  );
}
