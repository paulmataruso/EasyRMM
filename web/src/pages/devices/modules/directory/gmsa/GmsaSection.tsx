import { useState } from "react";
import { Lock } from "lucide-react";
import { Alert, Badge, Button, Card, InlineError, TableWrap } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { SkeletonGrid } from "../../skeletons";
import { useWinmodRead } from "../../winmod";
import { CreateGmsaDialog, CreateKdsKeyDialog, DeleteGmsaDialog, EditGmsaDialog } from "./GmsaDialogs";
import type { Gmsa, GmsaList, KdsKey } from "./types";

function KeyStatus({ kds }: { kds: KdsKey }) {
  switch (kds.state) {
    case "ready":
      return (
        <p className="text-sm">
          <Badge tone="ok">KDS root key ready</Badge> <span className="text-xs text-muted">In effect since {kds.effectiveAt ? formatDateTime(kds.effectiveAt) : "an unknown time"}.</span>
        </p>
      );
    case "waiting":
      return (
        <p className="text-sm">
          <Badge tone="warn">KDS root key not usable yet</Badge>{" "}
          <span className="text-xs text-muted">Accounts can be created from {kds.usableAt ? formatDateTime(kds.usableAt) : "a later time"}, once every domain controller has it.</span>
        </p>
      );
    case "none":
      return (
        <p className="text-sm">
          <Badge tone="warn">No KDS root key</Badge> <span className="text-xs text-muted">Domain controllers need it to make the passwords of service accounts.</span>
        </p>
      );
    default:
      return (
        <p className="text-sm">
          <Badge tone="neutral">KDS root key unknown</Badge> <span className="text-xs text-muted">This controller did not say whether there is one.</span>
        </p>
      );
  }
}

/** Group managed service accounts (ADR-0135): the accounts whose password Windows looks after, and the key it needs for that. */
export function GmsaSection({ deviceId, domain, forest, canManage }: { deviceId: string; domain: string; forest: string; canManage: boolean }) {
  const read = useWinmodRead<GmsaList>(deviceId, "active_directory.gmsa_list", {});
  const list = read.data?.data ?? null;
  const problem = read.data?.failure?.message ?? read.data?.lost ?? null;
  const [creating, setCreating] = useState(false);
  const [keying, setKeying] = useState(false);
  const [editing, setEditing] = useState<Gmsa | null>(null);
  const [deleting, setDeleting] = useState<Gmsa | null>(null);
  const done = (close: () => void) => (changed: boolean) => {
    close();
    if (changed) void read.refetch();
  };
  const canCreate = canManage && (list?.key.state === "ready" || list?.key.state === "unknown");

  return (
    <Card title="Service accounts">
      <div className="flex flex-col gap-3">
        <InlineError error={read.error} />
        {problem && <Alert tone="warn">{problem}</Alert>}
        {!list && !problem && !read.error && <SkeletonGrid columns={4} rows={3} />}
        {list && (
          <>
            <div className="flex flex-wrap items-center justify-between gap-2">
              <KeyStatus kds={list.key} />
              <div className="flex gap-2">
                {canManage && list.key.state === "none" && (
                  <Button size="sm" onClick={() => setKeying(true)}>
                    Create key
                  </Button>
                )}
                {canCreate && (
                  <Button size="sm" onClick={() => setCreating(true)}>
                    Create service account
                  </Button>
                )}
              </div>
            </div>
            {list.items.length === 0 ? (
              <p className="text-sm text-muted">There are no group managed service accounts in this domain.</p>
            ) : (
              <TableWrap>
                <table className="table-base">
                  <thead>
                    <tr>
                      <th scope="col">Name</th>
                      <th scope="col">May be used by</th>
                      <th scope="col">Service principal names</th>
                      <th scope="col">Password changes</th>
                      <th scope="col">
                        <span className="sr-only">Actions</span>
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    {list.items.map((a) => (
                      <tr key={a.id}>
                        <td>
                          {a.name}{" "}
                          {!a.enabled && <Badge tone="neutral">Disabled</Badge>}
                          {a.protection === "protected" && (
                            <Badge tone="info" icon={<Lock className="size-3" aria-hidden />} title={`Protected: ${a.reason}. EasyRMM never changes it.`}>
                              Protected
                            </Badge>
                          )}
                          <div className="text-xs text-muted">{a.dnsName}</div>
                          <div className="text-xs text-muted break-all" title="Where the account is kept">
                            {a.container}
                          </div>
                        </td>
                        <td>{a.allowed.length ? a.allowed.map((p) => p.name).join(", ") : <span className="text-muted">Nobody</span>}</td>
                        <td className="break-all">{a.spns.length ? a.spns.join(", ") : <span className="text-muted">None</span>}</td>
                        <td>{a.intervalDays ? `Every ${a.intervalDays} days` : "Not reported"}</td>
                        <td className="text-right">
                          {canManage && a.protection === "none" && (
                            <span className="inline-flex gap-1">
                              <Button size="sm" onClick={() => setEditing(a)}>
                                Change
                              </Button>
                              <Button size="sm" variant="danger-ghost" onClick={() => setDeleting(a)}>
                                Delete
                              </Button>
                            </span>
                          )}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </TableWrap>
            )}
            {list.more && <p className="text-xs text-muted">There are more accounts than are shown here.</p>}
          </>
        )}
      </div>
      {creating && <CreateGmsaDialog deviceId={deviceId} domain={domain} onClose={done(() => setCreating(false))} />}
      {editing && <EditGmsaDialog deviceId={deviceId} account={editing} onClose={done(() => setEditing(null))} />}
      {deleting && <DeleteGmsaDialog deviceId={deviceId} account={deleting} onClose={done(() => setDeleting(null))} />}
      {keying && <CreateKdsKeyDialog deviceId={deviceId} forest={forest} onClose={done(() => setKeying(false))} />}
    </Card>
  );
}
