// The computers picked one by one (ADR-0123, "Picked computers"): each goes to an existing site chosen for it.

import type { Organization, Site } from "../../../api/types";
import { Badge, Card, Select, TableWrap } from "../../../components/ui";
import type { Plan, PlanPicked } from "./api";
import { SORTS, sortReason } from "./words";

/** How destinations are chosen in the preview; without it the table only says where each computer went. */
export interface DestinationChoice {
  organizations: Organization[];
  sites: Site[];
  chosen: Record<string, string>;
  onChange: (agentId: string, siteId: string | undefined) => void;
  disabled: boolean;
  error: string | undefined;
}

export function PickedComputers({ plan, choice }: { plan: Plan; choice?: DestinationChoice }) {
  return (
    <Card title="Computers you picked">
      <div className="space-y-3">
        {choice?.error && (
          <p role="alert" className="text-sm text-danger">
            {choice.error}
          </p>
        )}
        {plan.picked.length > 0 && (
          <TableWrap>
            <table className="table-base">
              <thead>
                <tr>
                  <th>Computer</th>
                  <th>TacticalRMM</th>
                  <th>Operating system</th>
                  <th>Sort</th>
                  <th>Goes to</th>
                </tr>
              </thead>
              <tbody>
                {plan.picked.map((c) => (
                  <PickedRow key={c.trmmAgentId} computer={c} choice={choice} />
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
        {plan.pickedGone.length > 0 && <p className="text-sm text-muted">Gone from TRMM, nothing is deleted: {plan.pickedGone.map((g) => g.hostname).join(", ")}</p>}
      </div>
    </Card>
  );
}

function PickedRow({ computer: c, choice }: { computer: PlanPicked; choice: DestinationChoice | undefined }) {
  const sort = SORTS.find((s) => s.id === c.sort);
  const reason = sortReason(c.sort, c.reason);
  const where = c.siteId ? `${c.organizationName} / ${c.siteName}` : "—";
  return (
    <tr>
      <td>
        <span className="block font-medium">{c.hostname}</span>
        {c.serial && <span className="block text-xs text-muted">{c.serial}</span>}
      </td>
      <td>
        {c.trmmClientName} / {c.trmmSiteName}
      </td>
      <td>{c.operatingSystem || "—"}</td>
      <td>
        {sort && <Badge tone={sort.tone}>{sort.label}</Badge>}
        {reason && <span className="block text-xs text-muted">{reason}</span>}
      </td>
      <td>
        {!choice ? (
          where
        ) : c.fixed ? (
          <>
            <span className="block">{where}</span>
            <span className="block text-xs text-muted">Moved already; stays there.</span>
          </>
        ) : (
          <Select
            aria-label={`Destination for ${c.hostname}`}
            value={choice.chosen[c.trmmAgentId] ?? c.siteId ?? ""}
            disabled={choice.disabled}
            onChange={(e) => choice.onChange(c.trmmAgentId, e.target.value || undefined)}
          >
            <option value="">Choose a site…</option>
            {choice.organizations.map((o) => {
              const list = choice.sites.filter((s) => s.organizationId === o.id);
              if (list.length === 0) return null;
              return (
                <optgroup key={o.id} label={o.name}>
                  {list.map((s) => (
                    <option key={s.id} value={s.id}>
                      {s.name}
                    </option>
                  ))}
                </optgroup>
              );
            })}
          </Select>
        )}
      </td>
    </tr>
  );
}
