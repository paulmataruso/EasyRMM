import { useState } from "react";
import { DownloadCloud } from "lucide-react";
import { useList, useOrganizations, useSites } from "../../api/hooks";
import type { AutoInstallItem, DeviceGroup, SoftwarePolicyScope } from "../../api/types";
import { Badge, EmptyState, ErrorState, Spinner, SelectField, TableWrap } from "../../components/ui";
import { sourceLabel } from "./softwareCatalogText";

const SCOPE_WORDS: Record<SoftwarePolicyScope, string> = { org: "the organization", site: "the site", group: "the group" };

function definedAt(i: AutoInstallItem): string {
  if (i.scope === "group") return `Group ${i.groupName} (${i.siteName})`;
  if (i.scope === "site") return `Site ${i.siteName}`;
  return "Whole organization";
}

/**
 * What installs on a computer's check-in in one scope, with what the scope inherits: a group inherits its site's
 * and the organization's, a site the organization's. The most specific entry for a package decides, so an entry
 * switched off at a group is how that group opts out of what the organization installs everywhere.
 */
export function CheckInInstalls() {
  const orgs = useOrganizations();
  const [org, setOrg] = useState("");
  const [site, setSite] = useState("");
  const [group, setGroup] = useState("");
  const organizationId = org || orgs.items[0]?.id || "";
  const sites = useSites(organizationId || null);
  const groups = useList<DeviceGroup>(site ? `/sites/${site}/device-groups` : null);
  const list = useList<AutoInstallItem>(
    organizationId ? "/software/autoinstall" : null,
    { organizationId, ...(site ? { siteId: site } : {}), ...(site && group ? { groupId: group } : {}) },
    { keepPrevious: true },
  );
  const view: SoftwarePolicyScope = group ? "group" : site ? "site" : "org";
  return (
    <section className="mb-6" aria-labelledby="checkin-installs">
      <h2 id="checkin-installs" className="text-sm font-semibold">
        Installs on check-in
      </h2>
      <p className="mb-2 max-w-3xl text-sm text-muted">
        Packages and Office that are put on a computer when it checks in and does not have them, with nobody pressing a button. A site or a group inherits what the
        organization installs; switch an entry off for a site or group to opt it out.
      </p>
      <div className="mb-3 grid max-w-3xl grid-cols-1 gap-3 sm:grid-cols-3">
        <SelectField
          label="Organization"
          value={organizationId}
          onChange={(e) => {
            setOrg(e.target.value);
            setSite("");
            setGroup("");
          }}
        >
          {orgs.items.map((o) => (
            <option key={o.id} value={o.id}>
              {o.name}
            </option>
          ))}
        </SelectField>
        <SelectField
          label="Site"
          value={site}
          onChange={(e) => {
            setSite(e.target.value);
            setGroup("");
          }}
        >
          <option value="">All sites</option>
          {sites.items.map((s) => (
            <option key={s.id} value={s.id}>
              {s.name}
            </option>
          ))}
        </SelectField>
        <SelectField label="Device group" value={group} onChange={(e) => setGroup(e.target.value)} disabled={!site}>
          <option value="">All groups</option>
          {groups.items.map((g) => (
            <option key={g.id} value={g.id}>
              {g.name}
            </option>
          ))}
        </SelectField>
      </div>
      {!organizationId ? null : list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState title="Nothing installs on check-in here" icon={<DownloadCloud className="size-8" aria-hidden />}>
          Turn on “Install on check-in” in a policy below, or “Install automatically on new computers” in an Office deployment.
        </EmptyState>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th>Package</th>
                <th>Set at</th>
                <th>Here</th>
              </tr>
            </thead>
            <tbody>
              {list.items.map((i) => (
                <tr key={`${i.kind}-${i.id}`}>
                  <td>
                    <div className="font-medium text-fg">{i.name}</div>
                    <div className="text-xs text-muted">{i.kind === "office" ? "Office deployment" : sourceLabel(i.source as never)}</div>
                  </td>
                  <td>
                    {definedAt(i)} {i.inherited && <Badge tone="info">Inherited</Badge>}
                  </td>
                  <td>
                    {i.installs ? (
                      <Badge tone="ok">Installs</Badge>
                    ) : (
                      <Badge tone="warn" title={i.overrides ? `Stops what ${SCOPE_WORDS[i.overrides]} installs` : undefined}>
                        Opted out
                      </Badge>
                    )}
                    {i.installs && view !== i.scope && <span className="sr-only"> (inherited)</span>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
    </section>
  );
}
