// Preview (the import, rolled back) and Import (the same, written).

import { Fragment, useEffect, useRef, type ReactNode } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { pathKey } from "../../../api/hooks";
import { Alert, Badge, Button, Card, Spinner, TableWrap } from "../../../components/ui";
import { plural } from "../../../lib/format";
import { TimeZoneField } from "../../organizations/SiteFormDialog";
import { BASE, keyed, type Plan, type PlanCounts, type PlanSite, type TrmmImport } from "./api";
import { CallError, dropRefused, KeyPrompt, useCall, type HeldKey } from "./shared";
import { ACTIONS, SORTS, sortReason } from "./words";

/** The time zones the person chose, by TRMM site ID. */
export type Zones = Record<string, string>;

const ZONE_FROM: Record<string, string> = {
  chosen: "Chosen by you.",
  computers: "Most of its computers report this zone.",
  default: "No computer reported a zone, so this is UTC.",
};

export function PreviewStep({ imp, apiKey, zones, onZones, onImported }: {
  imp: TrmmImport;
  apiKey: HeldKey;
  zones: Zones;
  onZones: (z: Zones) => void;
  onImported: (plan: Plan) => void;
}) {
  const client = useQueryClient();
  const preview = useCall<Plan>();
  const write = useCall<Plan>();
  const asked = useRef("");
  const key = apiKey.value;
  const { run } = preview;
  function read(k: string) {
    write.reset();
    void run(() => keyed<Plan>("POST", `/${imp.id}/preview`, k, { timezones: zones }));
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
    const result = await write.run(() => keyed<Plan>("POST", `/${imp.id}/import`, key, { timezones }));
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
          <Button onClick={() => read(key)}>Try again</Button>
        </div>
      );
    }
    return <Spinner label="Reading TacticalRMM…" />;
  }

  return (
    <div className="flex flex-col gap-5">
      <Alert tone="info" title="Nothing has been written yet">
        This is what Import will do.
      </Alert>
      <PlanView
        plan={plan}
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
      {prompt}
      <CallError error={write.error ?? preview.error} />
      <div className="flex flex-wrap gap-2">
        <Button variant="primary" onClick={() => void doImport()} loading={write.pending} disabled={!key || preview.pending}>
          Import
        </Button>
        <Button onClick={() => read(key)} loading={preview.pending} disabled={!key}>
          Preview again
        </Button>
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
      <Alert tone="ok" title="Imported">
        {countsText(result?.counts ?? imp.importCounts)}
      </Alert>
      {result && <PlanView plan={result} done />}
      <div>
        <Button variant="primary" onClick={onMove}>
          Choose computers to move
        </Button>
      </div>
    </div>
  );
}

const DONE: Record<string, string> = { create: "Created", join: "Joined", linked: "Linked" };

function ActionBadge({ action, done }: { action: string; done: boolean }) {
  const a = ACTIONS[action] ?? { label: action, tone: "neutral" as const };
  return <Badge tone={a.tone}>{done ? (DONE[action] ?? a.label) : a.label}</Badge>;
}

function PlanView({ plan, zone, done = false }: { plan: Plan; zone?: (s: PlanSite) => ReactNode; done?: boolean }) {
  return (
    <>
      {plan.organizations.map((o) => (
        <Card
          key={o.trmmClientId}
          title={
            <span className="flex flex-wrap items-center gap-2">
              Organization {o.name} <ActionBadge action={o.action} done={done} />
              {o.name !== o.trmmName && <span className="font-normal text-muted">TRMM client {o.trmmName}</span>}
            </span>
          }
        >
          <div className="space-y-5">
            {o.sites.map((s) => (
              <section key={s.trmmSiteId} aria-label={`Site ${s.name}`} className="space-y-2">
                <h3 className="flex flex-wrap items-center gap-2 text-sm font-semibold">
                  Site {s.name} <ActionBadge action={s.action} done={done} />
                  <span className="font-normal text-muted">{plural(s.computers.length, "computer")}</span>
                </h3>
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
