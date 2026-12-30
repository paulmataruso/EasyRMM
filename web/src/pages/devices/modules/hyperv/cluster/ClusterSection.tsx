import { Link } from "react-router";
import { useState } from "react";
import { useList } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { useUrlState } from "../../../../../lib/urlState";
import { Alert, Badge, Button, Card, EmptyState, InlineError, TableWrap, type Tone } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { SkeletonTable } from "../../skeletons";
import { useWinmodRead } from "../../winmod";
import { enumText } from "../core/vmText";
import { refusalText } from "../refusals";
import { shortName } from "../replica/useReplica";
import { MoveRoleDialog, RoleStorageDialog, StartRoleButton } from "./RoleDialogs";
import { StopRoleDialog } from "./StopRoleDialog";
import type { ClusterRole, ClusterStatus } from "./types";

const NOT_READ: Record<Exclude<ClusterStatus["state"], "ok">, string> = {
  not_clustered: "This computer is not in a failover cluster.",
  service_stopped: "The Cluster service of this node is not running, so the cluster cannot be read from here.",
  tools_missing: "This node has no failover cluster PowerShell module, so the cluster cannot be read. Add the Windows feature Failover Cluster Module for Windows PowerShell.",
};

const NODE_TONE: Record<string, Tone> = { up: "ok", down: "danger", paused: "warn", joining: "info" };
const ROLE_TONE: Record<string, Tone> = { online: "ok", failed: "danger", offline: "neutral", partial_online: "warn", pending: "info" };

/** The failover cluster as this node sees it (ADR-0115 section 7): its nodes and their computers in EasyRMM, its virtual machines and its shared volumes, with the moves, the stop and the start of a clustered virtual machine. */
export function ClusterSection({ device }: { device: Device }) {
  const url = useUrlState();
  const { can } = useAuth();
  const [acting, setActing] = useState<{ role: ClusterRole; what: "move" | "storage" | "stop" } | null>(null);
  const read = useWinmodRead<ClusterStatus>(device.id, "hyperv.cluster_status", {});
  const c = read.data?.data ?? null;
  const failure = read.data?.failure ?? null;
  const lost = read.data?.lost ?? null;
  if (read.isPending && !read.data) return <SkeletonTable title="Cluster nodes" columns={3} rows={3} />;
  if (failure) return <InlineError error={new Error(refusalText(failure))} />;
  if (!c) return <Alert tone="warn">{lost ?? "The cluster could not be read."}</Alert>;
  if (c.state !== "ok") return <Alert tone={c.state === "not_clustered" ? "info" : "warn"}>{NOT_READ[c.state]}</Alert>;
  const here = shortName(c.localNode);
  return (
    <div className="flex flex-col gap-4">
      {c.cauRunning === true && <Alert tone="warn">A Cluster-Aware Updating run is in progress on this cluster.</Alert>}
      {c.cauRunning === null && <Alert tone="info">Whether a Cluster-Aware Updating run is in progress is not known.</Alert>}
      <Card title={`Nodes of ${c.name}`} padded={false}>
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Node</th>
                <th scope="col">State</th>
                <th scope="col">In EasyRMM</th>
              </tr>
            </thead>
            <tbody>
              {c.nodes.map((n) => (
                <tr key={n.name}>
                  <td className="font-medium">{n.name}</td>
                  <td>
                    <Badge tone={NODE_TONE[n.state] ?? "neutral"}>{enumText(n.state)}</Badge>
                  </td>
                  <td>{shortName(n.name) === here ? "This computer" : <NodeDevice device={device} node={n.name} />}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      </Card>
      <Card title="Clustered virtual machines" padded={false}>
        {c.truncated && <Alert tone="warn">This cluster has more than 1000 virtual machine roles. The first 1000 are shown.</Alert>}
        {c.roles.length === 0 ? (
          <EmptyState title="No virtual machine roles" compact>No virtual machine is a role of this cluster.</EmptyState>
        ) : (
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Virtual machine role</th>
                  <th scope="col">Owner node</th>
                  <th scope="col">State</th>
                  <th scope="col">
                    <span className="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {c.roles.map((r) => (
                  <tr key={r.groupId}>
                    <td className="font-medium">
                      {r.vmId && shortName(r.ownerNode) === here ? (
                        <Button variant="ghost" size="sm" onClick={() => url.go({ section: "machines", vm: r.vmId })}>{r.name}</Button>
                      ) : (
                        r.name
                      )}
                    </td>
                    <td>{r.ownerNode}</td>
                    <td>
                      <Badge tone={ROLE_TONE[r.state] ?? "neutral"}>{enumText(r.state)}</Badge>
                    </td>
                    <td>
                      <div className="flex flex-wrap justify-end gap-1">
                        {can("hyperv.operate") && r.vmId && (r.state === "offline" || r.state === "failed") && <StartRoleButton device={device} role={r} />}
                        {can("hyperv.operate") && r.vmId && shortName(r.ownerNode) === here && (r.state === "online" || r.state === "partial_online") && (
                          <Button size="sm" disabled={!device.online} onClick={() => setActing({ role: r, what: "stop" })}>
                            Stop…
                          </Button>
                        )}
                        {can("hyperv.manage") && r.vmId && shortName(r.ownerNode) === here && (
                          <>
                            <Button size="sm" disabled={!device.online} onClick={() => setActing({ role: r, what: "move" })}>
                              Move to another node…
                            </Button>
                            <Button size="sm" disabled={!device.online} onClick={() => setActing({ role: r, what: "storage" })}>
                              Move storage…
                            </Button>
                          </>
                        )}
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <Card title="Cluster shared volumes" padded={false}>
        {c.volumes.length === 0 ? (
          <EmptyState title="No cluster shared volumes" compact>This cluster has no cluster shared volume.</EmptyState>
        ) : (
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Volume</th>
                  <th scope="col">State</th>
                  <th scope="col">Free</th>
                  <th scope="col">Owner node</th>
                  <th scope="col">Access</th>
                </tr>
              </thead>
              <tbody>
                {c.volumes.map((v) => (
                  <tr key={v.id}>
                    <td>
                      <div className="font-medium">{v.name}</div>
                      <div className="break-all text-xs text-muted">{v.path}</div>
                    </td>
                    <td>{enumText(v.state)}</td>
                    <td className="tabular-nums">{v.sizeBytes === null || v.freeBytes === null ? "Unknown" : `${formatSize(v.freeBytes)} of ${formatSize(v.sizeBytes)}`}</td>
                    <td>{v.ownerNode}</td>
                    <td>{v.redirected === null ? "Unknown" : v.redirected ? <Badge tone="warn">Redirected</Badge> : "Direct"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      {acting?.what === "stop" && <StopRoleDialog device={device} role={acting.role} onClose={() => setActing(null)} />}
      {acting?.what === "move" && <MoveRoleDialog device={device} cluster={c} role={acting.role} onClose={() => setActing(null)} />}
      {acting?.what === "storage" && <RoleStorageDialog device={device} cluster={c} role={acting.role} onClose={() => setActing(null)} />}
    </div>
  );
}

/** The computer of the organization that a node is, found by its name. A node without an EasyRMM agent is shown and is never a target of anything. */
function NodeDevice({ device, node }: { device: Device; node: string }) {
  const list = useList<Device>("/devices", { organizationId: device.organizationId, q: shortName(node), limit: 50 });
  if (list.isPending) return <span className="text-muted">Looking…</span>;
  if (list.isError) return <span className="text-muted">Unknown</span>;
  const found = list.items.filter((d) => d.platform === "windows" && d.agent !== null && !d.replaced && shortName(d.hostname || d.name) === shortName(node));
  if (found.length > 1) return <span>Two or more computers have this name</span>;
  const [match] = found;
  if (match) return <Link to={`/devices/${match.id}`} className="underline">{match.name}</Link>;
  return <span>{list.next ? "Unknown: too many computers match this name" : "No EasyRMM agent"}</span>;
}
