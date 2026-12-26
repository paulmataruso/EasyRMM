import { Link } from "react-router";
import type { Device, Platform } from "../../../api/types";
import { Badge, Card, Dot } from "../../../components/ui";
import { formatNumber, plural } from "../../../lib/format";
import { scopeLink, useScopeDevices, type Scope } from "./data";

const PLATFORMS: [Platform, string][] = [
  ["windows", "Windows"],
  ["linux", "Linux"],
  ["macos", "macOS"],
  ["other", "Other"],
];
const OUTDATED_SHOWN = 4;

/** An agent someone can act on: a newer build is waiting for it, or its update failed. */
const outdated = (d: Device) => d.agent?.update?.status === "available" || d.agent?.update?.status === "failed";

/** The scope's computers by kind and platform, and those whose EasyRMM agent is behind. Nothing where there are none. */
export function DevicesCard({ scope }: { scope: Scope }) {
  const devices = useScopeDevices(scope);
  const all = devices.items;
  if (!devices.allowed || all.length === 0) return null;
  const online = all.filter((d) => d.online).length;
  const servers = all.filter((d) => d.kind === "server").length;
  const workstations = all.filter((d) => d.kind === "workstation").length;
  const behind = all.filter(outdated);
  return (
    <Card
      title="Devices"
      actions={
        <Link to={scopeLink("/devices", scope)} className="text-xs text-accent hover:underline">
          All devices
        </Link>
      }
    >
      <div className="mb-3 flex flex-wrap gap-2">
        <Link to={scopeLink("/devices", scope, { status: "online" })} className="rounded-full hover:underline">
          <Badge tone="ok" icon={<Dot tone="ok" />}>{`${formatNumber(online)} online`}</Badge>
        </Link>
        <Link to={scopeLink("/devices", scope, { status: "offline" })} className="rounded-full hover:underline">
          <Badge tone="neutral" icon={<Dot tone="neutral" />}>{`${formatNumber(all.length - online)} offline`}</Badge>
        </Link>
      </div>
      {servers + workstations > 0 && (
        <p className="mb-3 text-sm">
          {plural(servers, "server")} and {plural(workstations, "workstation")}
          {all.length > servers + workstations && `, ${formatNumber(all.length - servers - workstations)} of unknown kind`}
        </p>
      )}
      <ul className="flex flex-col gap-2" aria-label="Devices by platform">
        {PLATFORMS.map(([platform, label]) => {
          const of = all.filter((d) => d.platform === platform);
          if (of.length === 0) return null;
          const up = of.filter((d) => d.online).length;
          return (
            <li key={platform} className="text-sm">
              <div className="flex justify-between gap-2">
                <span>{label}</span>
                <span className="text-xs text-muted tabular-nums">
                  {formatNumber(up)} of {formatNumber(of.length)} online
                </span>
              </div>
              <div className="mt-1 h-1.5 overflow-hidden rounded-full bg-neutral-soft" aria-hidden>
                <div className="h-full rounded-full bg-accent" style={{ width: `${(of.length / all.length) * 100}%` }} />
              </div>
            </li>
          );
        })}
      </ul>
      {behind.length > 0 && (
        <div className="mt-4 border-t border-line pt-3">
          <h3 className="mb-1.5 text-xs font-medium text-muted">
            {plural(behind.length, "agent")} to update
          </h3>
          <ul className="flex flex-col gap-1 text-sm">
            {behind.slice(0, OUTDATED_SHOWN).map((d) => (
              <li key={d.id} className="flex justify-between gap-2">
                <Link to={`/devices/${d.id}`} className="truncate text-accent hover:underline">
                  {d.name}
                </Link>
                <span className="text-xs text-muted">{d.agent?.update?.status === "failed" ? "Update failed" : d.agent?.version}</span>
              </li>
            ))}
          </ul>
          {behind.length > OUTDATED_SHOWN && <p className="mt-1 text-xs text-muted">and {formatNumber(behind.length - OUTDATED_SHOWN)} more</p>}
        </div>
      )}
    </Card>
  );
}
