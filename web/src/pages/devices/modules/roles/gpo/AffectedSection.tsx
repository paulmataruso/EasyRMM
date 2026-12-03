import type { Device } from "../../../../../api/types";
import { Alert, Badge, InlineError, TableWrap } from "../../../../../components/ui";
import { SkeletonTable } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import { MODULE } from "./gpoText";
import type { Affected } from "./admx";

/**
 * How many computers and users a GPO reaches (ADR-0083 section 3): the enabled accounts under the containers it is linked to, each
 * counted once. Security filtering and the WMI filter narrow this further and are named, not applied: the count is the most it can reach.
 */
export function AffectedSection({ device, gpoId }: { device: Device; gpoId: string }) {
  const read = useWinmodRead<Affected>(device.id, `${MODULE}.gpo_affected`, { id: gpoId });
  const a = read.data?.data ?? null;
  return (
    <section aria-label="Who it reaches">
      <h3 className="mb-1 text-sm font-semibold">Who it reaches</h3>
      <InlineError error={read.error} />
      {read.data?.failure && <Alert tone="warn">{failureText(read.data.failure)}</Alert>}
      {!a && !read.data?.failure && <SkeletonTable columns={4} rows={2} />}
      {a && (
        <>
          <p className="text-sm">
            Up to <strong>{a.computers}</strong> computers and <strong>{a.users}</strong> users{a.cut ? " (at least; the count stopped at a large size)" : ""}.{" "}
            {a.everyone ? "It applies to Authenticated Users" : `It applies only to ${a.applyTo.map((t) => t.name).join(", ") || "nobody"}`}
            {a.wmiFilter ? `, and only where the WMI filter ${a.wmiFilter} is true` : ""}.
          </p>
          {a.siteLinks > 0 && <p className="text-xs text-muted">It is also linked to {a.siteLinks} site(s); computers in a site are not counted here.</p>}
          {a.links.length > 0 && (
            <TableWrap className="mt-2">
              <table className="table-base">
                <thead><tr><th scope="col">Linked to</th><th scope="col">Computers</th><th scope="col">Users</th><th scope="col"><span className="sr-only">State</span></th></tr></thead>
                <tbody>
                  {a.links.map((l) => (
                    <tr key={l.target}>
                      <td>{l.name} <div className="break-all text-xs text-muted">{l.target}</div></td>
                      <td>{l.enabled ? l.computers : "—"}</td>
                      <td>{l.enabled ? l.users : "—"}</td>
                      <td>{!l.enabled && <Badge tone="warn">link disabled</Badge>} {l.enforced && <Badge tone="info">enforced</Badge>}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
        </>
      )}
    </section>
  );
}
