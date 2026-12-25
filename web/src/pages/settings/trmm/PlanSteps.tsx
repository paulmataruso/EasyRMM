// Preview (the import, rolled back) and Import (the same, written).

import { Fragment, useEffect, useRef, useState, type ReactNode } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { ApiError } from "../../../api/client";
import { pathKey, useOrganizations, useSites } from "../../../api/hooks";
import { Alert, Badge, Button, Card, Spinner, TableWrap } from "../../../components/ui";
import { plural } from "../../../lib/format";
import { TimeZoneField } from "../../organizations/SiteFormDialog";
import { BASE, keyed, type Joins, type Plan, type PlanCounts, type PlanOrg, type PlanSite, type TrmmImport } from "./api";
import { DefaultOrganization, SiteDestination } from "./JoinChoice";
import { PickedComputers } from "./PickedComputers";
import { CallError, dropRefused, KeyPrompt, useCall, type HeldKey } from "./shared";
import { ACTIONS, SORTS, sortReason } from "./words";

/** The time zones the person chose, by TRMM site ID. */
export type Zones = Record<string, string>;

export const NO_JOINS: Joins = { organizations: {}, sites: {}, newSiteOrganizations: {}, computers: {} };

/** The preview's and the import's body; a map with nothing chosen is left out. */
function planBody(timezones: Zones, joins: Joins) {
  return {
    timezones,
    ...(Object.keys(joins.organizations).length > 0 && { organizations: joins.organizations }),
    ...(Object.keys(joins.sites).length > 0 && { sites: joins.sites }),
    ...(Object.keys(joins.newSiteOrganizations).length > 0 && { newSiteOrganizations: joins.newSiteOrganizations }),
    ...(Object.keys(joins.computers).length > 0 && { computers: joins.computers }),
  };
}

const ZONE_FROM: Record<string, string> = {
  chosen: "Chosen by you.",
  computers: "Most of its computers report this zone.",
  default: "No computer reported a zone, so this is UTC.",
};

export function PreviewStep({ imp, apiKey, zones, onZones, joins, onJoins, onImported }: {
  imp: TrmmImport;
  apiKey: HeldKey;
  zones: Zones;
  onZones: (z: Zones) => void;
  joins: Joins;
  onJoins: (j: Joins) => void;
  onImported: (plan: Plan) => void;
}) {
  const client = useQueryClient();
  const preview = useCall<Plan>();
  const write = useCall<Plan>();
  const asked = useRef("");
  const organizations = useOrganizations().items;
  const sites = useSites().items;
  // The choice changed last: a refusal of it is shown there.
  const [changed, setChanged] = useState<{ field: keyof Joins; id: number | string } | null>(null);
  const key = apiKey.value;
  const { run } = preview;
  function read(k: string, chosen: Joins = joins) {
    write.reset();
    void run(() => keyed<Plan>("POST", `/${imp.id}/preview`, k, planBody(zones, chosen)));
  }

  // The preview reads itself once for each key entered.
  useEffect(() => {
    if (!key || asked.current === key) return;
    asked.current = key;
    read(key);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);
  const failed = (error: unknown) => {
    if (!error) return;
    asked.current = "";
    dropRefused(error, apiKey);
  };
  // eslint-disable-next-line react-hooks/exhaustive-deps
  useEffect(() => failed(preview.error), [preview.error]);
  // eslint-disable-next-line react-hooks/exhaustive-deps
  useEffect(() => failed(write.error), [write.error]);

  const plan = preview.data;
  const newSites = plan?.organizations.flatMap((o) => o.sites).filter((s) => s.action === "create") ?? [];

  async function doImport() {
    // What the preview shows is what is imported, time zones included.
    const timezones: Zones = { ...zones };
    for (const s of newSites) timezones[s.trmmSiteId] ??= s.timezone;
    const result = await write.run(() => keyed<Plan>("POST", `/${imp.id}/import`, key, planBody(timezones, joins)));
    if (!result) return;
    await Promise.all([BASE, "/organizations", "/sites", "/audit"].map((p) => client.invalidateQueries({ queryKey: pathKey(p) })));
    onImported(result);
  }

  const prompt = !key && <KeyPrompt why="The key is needed to read the computers of the chosen sites." onKey={apiKey.set} error={preview.error ?? write.error} />;
  if (!plan) {
    if (prompt) return <>{prompt}</>;
    if (preview.error) {
      return (
        <div className="flex flex-col items-start gap-3">
          <CallError error={preview.error} />
          <div className="flex flex-wrap gap-2">
            <Button onClick={() => read(key)}>Try again</Button>
            {Object.values(joins).some((m) => Object.keys(m).length > 0) && (
              <Button
                onClick={() => {
                  onJoins(NO_JOINS);
                  read(key, NO_JOINS);
                }}
              >
                Clear my choices
              </Button>
            )}
          </div>
        </div>
      );
    }
    return <Spinner label="Reading TacticalRMM…" />;
  }

  const refusal = (field: keyof Joins, id: number | string) =>
    preview.error instanceof ApiError && changed?.field === field && changed.id === id ? (preview.error.field(field) ?? undefined) : undefined;
  // A refusal of a picked computer's destination is shown by their table, whichever was chosen last.
  const computersRefused = preview.error instanceof ApiError ? (preview.error.field("computers") ?? undefined) : undefined;
  const refusedOnRow = computersRefused !== undefined || (changed !== null && refusal(changed.field, changed.id) !== undefined);
  const homeless = plan.picked.some((p) => !p.fixed && !(joins.computers[p.trmmAgentId] ?? p.siteId));
  const locked = !key || preview.pending || write.pending;

  function choose(field: keyof Joins, trmmId: number | string, value: string | undefined) {
    const next: Joins = {
      organizations: { ...joins.organizations },
      sites: { ...joins.sites },
      newSiteOrganizations: { ...joins.newSiteOrganizations },
      computers: { ...joins.computers },
    };
    if (value) next[field][trmmId] = value;
    else delete next[field][trmmId];
    // A site goes to an existing site or to a new one, not both.
    if (value && field === "sites") delete next.newSiteOrganizations[trmmId];
    if (value && field === "newSiteOrganizations") delete next.sites[trmmId];
    setChanged({ field, id: trmmId });
    onJoins(next);
    read(key, next);
  }

  return (
    <div className="flex flex-col gap-5">
      <Alert tone="info" title="Nothing has been written yet">
        This is what Import will do.
      </Alert>
      <p className="text-sm text-muted">
        Any TacticalRMM site can go to any site of any organization. Computers that already have EasyRMM&rsquo;s agent in the site you choose are linked, not
        installed again.
      </p>
      <PlanView
        plan={plan}
        orgChoice={(o) => (
          <DefaultOrganization
            org={o}
            organizations={organizations}
            value={joins.organizations[o.trmmClientId]}
            onChange={(id) => choose("organizations", o.trmmClientId, id)}
            disabled={locked}
            error={refusal("organizations", o.trmmClientId)}
          />
        )}
        siteChoice={(o, s) => (
          <SiteDestination
            org={o}
            site={s}
            organizations={organizations}
            sites={sites}
            defaultChoice={joins.organizations[o.trmmClientId]}
            siteChoice={joins.sites[s.trmmSiteId]}
            newChoice={joins.newSiteOrganizations[s.trmmSiteId]}
            onSite={(id) => choose("sites", s.trmmSiteId, id)}
            onNew={(id) => choose("newSiteOrganizations", s.trmmSiteId, id)}
            disabled={locked}
            siteError={refusal("sites", s.trmmSiteId)}
            newError={refusal("newSiteOrganizations", s.trmmSiteId)}
          />
        )}
        zone={(s) =>
          s.action === "create" ? (
            <div className="max-w-sm">
              <TimeZoneField
                label={`Time zone for ${s.name}`}
                value={zones[s.trmmSiteId] ?? s.timezone}
                onChange={(v) => onZones({ ...zones, [s.trmmSiteId]: v })}
                hint={zones[s.trmmSiteId] === undefined ? ZONE_FROM[s.timezoneFrom] : ZONE_FROM.chosen}
              />
            </div>
          ) : (
            <p className="text-sm text-muted">Time zone {s.timezone}. An existing site keeps its own.</p>
          )
        }
      />
      {(plan.picked.length > 0 || plan.pickedGone.length > 0) && (
        <PickedComputers
          plan={plan}
          choice={{
            organizations,
            sites,
            chosen: joins.computers,
            onChange: (agent, site) => choose("computers", agent, site),
            disabled: locked,
            error: computersRefused,
          }}
        />
      )}
      {prompt}
      <CallError error={write.error ?? (refusedOnRow ? null : preview.error)} />
      <div className="flex flex-wrap gap-2">
        <Button variant="primary" onClick={() => void doImport()} loading={write.pending} disabled={!key || preview.pending || Boolean(preview.error) || homeless}>
          Import
        </Button>
        <Button onClick={() => read(key)} loading={preview.pending} disabled={!key}>
          Preview again
        </Button>
        {homeless && <span className="self-center text-sm text-muted">Choose where each computer goes.</span>}
      </div>
    </div>
  );
}

function countsText(c: Partial<PlanCounts>): string {
  return [
    `Organizations: ${c.organizationsCreated ?? 0} created, ${c.organizationsJoined ?? 0} joined, ${c.organizationsLinked ?? 0} already linked.`,
    `Sites: ${c.sitesCreated ?? 0} created, ${c.sitesJoined ?? 0} joined, ${c.sitesLinked ?? 0} already linked.`,
    `Computers: ${c.computers ?? 0}, of them ${c.computersNew ?? 0} new, ${c.computersUpdated ?? 0} updated, ${c.already ?? 0} already in EasyRMM, ${c.gone ?? 0} gone from TRMM.`,
  ].join(" ");
}

export function ImportStep({ imp, result, onMove }: { imp: TrmmImport; result: Plan | null; onMove: () => void }) {
  return (
    <div className="flex flex-col gap-5">
      <Alert tone="info" title="Imported to the list. Nothing is installed yet">
        <p>{countsText(result?.counts ?? imp.importCounts)}</p>
        <p className="mt-1">
          Computers without EasyRMM&rsquo;s agent are now listed in EasyRMM as waiting. The agent goes on a computer only when you move it.
        </p>
        <Button variant="primary" className="mt-2" onClick={onMove}>
          Choose computers to move
        </Button>
      </Alert>
      {result && <PlanView plan={result} done />}
      {result && (result.picked.length > 0 || result.pickedGone.length > 0) && <PickedComputers plan={result} />}
    </div>
  );
}

const DONE: Record<string, string> = { create: "Created", join: "Joined", linked: "Linked" };

function ActionBadge({ action, done }: { action: string; done: boolean }) {
  const a = ACTIONS[action] ?? { label: action, tone: "neutral" as const };
  return <Badge tone={a.tone}>{done ? (DONE[action] ?? a.label) : a.label}</Badge>;
}

function PlanView({ plan, zone, orgChoice, siteChoice, done = false }: {
  plan: Plan;
  zone?: (s: PlanSite) => ReactNode;
  orgChoice?: (o: PlanOrg) => ReactNode;
  siteChoice?: (o: PlanOrg, s: PlanSite) => ReactNode;
  done?: boolean;
}) {
  return (
    <>
      {plan.organizations.map((o) => (
        <Card
          key={o.trmmClientId}
          title={
            o.used ? (
              <span className="flex flex-wrap items-center gap-2">
                Organization {o.name} <ActionBadge action={o.action} done={done} />
                {o.name !== o.trmmName && <span className="font-normal text-muted">TRMM client {o.trmmName}</span>}
              </span>
            ) : (
              `TRMM client ${o.trmmName}`
            )
          }
        >
          <div className="space-y-5">
            {orgChoice?.(o)}
            {o.sites.map((s) => (
              <section key={s.trmmSiteId} aria-label={`Site ${s.name} in ${s.organizationName}`} className="space-y-2">
                <h3 className="flex flex-wrap items-center gap-2 text-sm font-semibold">
                  Site {s.name} <ActionBadge action={s.action} done={done} />
                  <span className="font-normal text-muted">
                    in {s.organizationName}
                    {s.organizationNew && !done ? " (new organization)" : ""}
                  </span>
                  <span className="font-normal text-muted">{plural(s.computers.length, "computer")}</span>
                </h3>
                {siteChoice?.(o, s)}
                {zone?.(s)}
                {s.computers.length > 0 && <ComputerTable site={s} />}
                {s.gone.length > 0 && <p className="text-sm text-muted">Gone from TRMM, nothing is deleted: {s.gone.map((g) => g.hostname).join(", ")}</p>}
              </section>
            ))}
          </div>
        </Card>
      ))}
    </>
  );
}

function ComputerTable({ site }: { site: PlanSite }) {
  return (
    <TableWrap>
      <table className="table-base">
        <thead>
          <tr>
            <th>Computer</th>
            <th>Operating system</th>
            <th>Reason</th>
          </tr>
        </thead>
        <tbody>
          {SORTS.map((group) => {
            const list = site.computers.filter((c) => c.sort === group.id);
            if (list.length === 0) return null;
            return (
              <Fragment key={group.id}>
                <tr>
                  <td colSpan={3} className="bg-raised">
                    <Badge tone={group.tone}>{group.label}</Badge> <span className="text-xs text-muted">{plural(list.length, "computer")}</span>
                  </td>
                </tr>
                {list.map((c) => (
                  <tr key={c.trmmAgentId}>
                    <td>
                      <span className="block font-medium">{c.hostname}</span>
                      {c.serial && <span className="block text-xs text-muted">{c.serial}</span>}
                    </td>
                    <td>{c.operatingSystem || "—"}</td>
                    <td className="text-muted">{sortReason(c.sort, c.reason) || "—"}</td>
                  </tr>
                ))}
              </Fragment>
            );
          })}
        </tbody>
      </table>
    </TableWrap>
  );
}
