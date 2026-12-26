import { useState } from "react";
import { Alert, Badge, Button, Card, InlineError, TableWrap } from "../../../../../components/ui";
import { SkeletonGrid } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import { SiteDialog, type SiteAsk } from "./SiteDialogs";
import type { AdSites } from "./types";

const DEFAULT_SITE = "Default-First-Site-Name";

const sameName = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();

/** Active Directory Sites and Services (ADR-0132): the forest's sites, subnets and site links, and the changes to them. */
export function SitesSection({ deviceId, canManage }: { deviceId: string; canManage: boolean }) {
  const read = useWinmodRead<AdSites>(deviceId, "active_directory.sites_read", {});
  const [ask, setAsk] = useState<SiteAsk | null>(null);
  const data = read.data?.data ?? null;
  const problem = read.data?.failure ? failureText(read.data.failure) : (read.data?.lost ?? null);
  return (
    <Card
      title="Sites"
      actions={
        data && canManage ? (
          <span className="flex gap-2">
            <Button size="sm" onClick={() => setAsk({ kind: "site_create" })} disabled={data.links.length === 0}>
              Create site
            </Button>
            <Button size="sm" onClick={() => setAsk({ kind: "subnet_create" })}>
              Create subnet
            </Button>
          </span>
        ) : undefined
      }
    >
      <InlineError error={read.error} />
      {problem && <Alert tone="warn">{problem}</Alert>}
      {!data && !problem && !read.error && <SkeletonGrid columns={4} rows={3} />}
      {data && (
        <div className="flex flex-col gap-4">
          {data.truncated && <Alert tone="info">The forest has more than is listed here.</Alert>}
          <TableWrap>
            <table className="table-base" aria-label="Sites">
              <thead>
                <tr>
                  <th scope="col">Site</th>
                  <th scope="col">Domain controllers</th>
                  <th scope="col">Subnets</th>
                  <th scope="col">
                    <span className="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {data.sites.map((s) => {
                  const subnets = data.subnets.filter((n) => sameName(n.site, s.name));
                  return (
                    <tr key={s.name}>
                      <td>
                        {s.name}
                        {s.topologyGenerator && <div className="text-xs text-muted">Links built by {s.topologyGenerator}</div>}
                      </td>
                      <td>
                        {s.servers.length === 0 ? (
                          <span className="text-muted">None</span>
                        ) : (
                          s.servers.map((v) => (
                            <div key={v.name}>
                              {v.name} {v.bridgehead && <Badge tone="info">Preferred bridgehead</Badge>}
                            </div>
                          ))
                        )}
                      </td>
                      <td>{subnets.length === 0 ? <span className="text-muted">None</span> : subnets.map((n) => <div key={n.name}>{n.name}</div>)}</td>
                      <td className="text-right">
                        {canManage && (
                          <span className="inline-flex gap-1">
                            <Button size="sm" onClick={() => setAsk({ kind: "site_rename", site: s })}>
                              Rename
                            </Button>
                            {!sameName(s.name, DEFAULT_SITE) && s.servers.length === 0 && subnets.length === 0 && (
                              <Button size="sm" variant="danger-ghost" onClick={() => setAsk({ kind: "site_delete", site: s })}>
                                Delete
                              </Button>
                            )}
                          </span>
                        )}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </TableWrap>
          {data.subnets.length === 0 ? (
            <p className="text-sm text-muted">No subnets are defined.</p>
          ) : (
            <TableWrap>
              <table className="table-base" aria-label="Subnets">
                <thead>
                  <tr>
                    <th scope="col">Subnet</th>
                    <th scope="col">Site</th>
                    <th scope="col">Location</th>
                    <th scope="col">
                      <span className="sr-only">Actions</span>
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {data.subnets.map((n) => (
                    <tr key={n.name}>
                      <td>{n.name}</td>
                      <td>{n.site || <span className="text-muted">None</span>}</td>
                      <td className="text-muted">{n.location}</td>
                      <td className="text-right">
                        {canManage && (
                          <span className="inline-flex gap-1">
                            <Button size="sm" onClick={() => setAsk({ kind: "subnet_set_site", subnet: n })}>
                              Move
                            </Button>
                            <Button size="sm" variant="danger-ghost" onClick={() => setAsk({ kind: "subnet_delete", subnet: n })}>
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
          <TableWrap>
            <table className="table-base" aria-label="Site links">
              <thead>
                <tr>
                  <th scope="col">Site link</th>
                  <th scope="col">Sites</th>
                  <th scope="col">Cost</th>
                  <th scope="col">Replicates every</th>
                  <th scope="col">
                    <span className="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {data.links.map((l) => (
                  <tr key={`${l.transport}/${l.name}`}>
                    <td>
                      {l.name}
                      {l.transport !== "IP" && <div className="text-xs text-muted">{l.transport}</div>}
                    </td>
                    <td>{l.sites.join(", ")}</td>
                    <td>{l.cost ?? "Not set"}</td>
                    <td>
                      {l.intervalMinutes === null ? "Not set" : `${l.intervalMinutes} minutes`}
                      {l.scheduled && <div className="text-xs text-muted">Only at scheduled hours</div>}
                    </td>
                    <td className="text-right">
                      {canManage && (
                        <Button size="sm" onClick={() => setAsk({ kind: "sitelink_set", link: l })}>
                          Change
                        </Button>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        </div>
      )}
      {data && (
        <SiteDialog
          ask={ask}
          deviceId={deviceId}
          data={data}
          onClose={(changed) => {
            setAsk(null);
            if (changed) void read.refetch();
          }}
        />
      )}
    </Card>
  );
}
