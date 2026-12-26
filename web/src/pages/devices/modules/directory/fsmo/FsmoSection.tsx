import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { Alert, Button, Card, Dot, InlineError, SelectField } from "../../../../../components/ui";
import { SkeletonGrid } from "../../skeletons";
import { useWinmodRead } from "../../winmod";
import { ActionDialog, Done } from "../ActionDialog";
import { confirmFor, useWinmod } from "../useWinmod";

// Domain controller roles (ADR-0134): who holds the five operations master roles, and moving them.

export interface RoleHolder {
  role: string;
  holder: string;
  site: string;
  answers: boolean;
}
export interface RoleController {
  name: string;
  domain: string;
  site: string;
  globalCatalog: boolean;
}
export interface DirectoryRoles {
  domain: string;
  forest: string;
  multiDomain: boolean;
  allGlobalCatalog: boolean;
  complete: boolean;
  roles: RoleHolder[];
  controllers: RoleController[];
}

const ROLES: Record<string, { name: string; forestWide: boolean; does: string; down: string }> = {
  schema: {
    name: "Schema master",
    forestWide: true,
    does: "Makes changes to the directory's schema.",
    down: "Schema changes, such as preparing for Exchange or a newer Windows Server, cannot be made.",
  },
  naming: {
    name: "Domain naming master",
    forestWide: true,
    does: "Adds and removes domains in the forest.",
    down: "Domains and application partitions cannot be added or removed.",
  },
  pdc: {
    name: "PDC emulator",
    forestWide: false,
    does: "Takes password changes first, handles lockouts and is the domain's clock.",
    down: "New passwords may be refused for a while, lockouts behave oddly and clocks can drift.",
  },
  rid: {
    name: "RID master",
    forestWide: false,
    does: "Hands each controller the numbers it needs to create accounts.",
    down: "Once a controller has used up its numbers, it cannot create users, groups or computers.",
  },
  infrastructure: {
    name: "Infrastructure master",
    forestWide: false,
    does: "Keeps references to objects of other domains up to date.",
    down: "Names of members from other domains can be out of date in group lists.",
  },
};

const same = (a: string, b: string) => a.toLowerCase() === b.toLowerCase();
const short = (name: string) => name.split(".")[0]!;

export function FsmoSection({ deviceId, canManage }: { deviceId: string; canManage: boolean }) {
  const read = useWinmodRead<DirectoryRoles>(deviceId, "active_directory.fsmo_read", {});
  const client = useQueryClient();
  const [moving, setMoving] = useState(false);
  const data = read.data?.data ?? null;
  const problem = read.data?.failure?.message ?? read.data?.lost ?? null;
  return (
    <Card
      title="Domain controller roles"
      actions={
        canManage && data ? (
          <Button size="sm" onClick={() => setMoving(true)}>
            Move roles
          </Button>
        ) : undefined
      }
    >
      <InlineError error={read.error} />
      {problem && !data && <Alert tone="warn">{problem}</Alert>}
      {!data && !problem && !read.error && <SkeletonGrid columns={3} rows={5} />}
      {data && (
        <div className="flex flex-col gap-3">
          {!data.complete && <Alert tone="warn">A domain of the forest did not answer, so its controllers are not listed.</Alert>}
          <ul className="flex flex-col divide-y divide-line">
            {data.roles.map((r) => {
              const info = ROLES[r.role];
              return (
                <li key={r.role} className="py-2 first:pt-0 last:pb-0">
                  <div className="flex flex-wrap items-center justify-between gap-2 text-sm">
                    <span className="font-medium">
                      {info?.name ?? r.role}{" "}
                      <span className="text-xs font-normal text-muted">{info?.forestWide ? `forest ${data.forest}` : `domain ${data.domain}`}</span>
                    </span>
                    <span className="flex items-center gap-2">
                      <Dot tone={r.answers ? "ok" : "danger"} />
                      {r.holder}
                      <span className="text-xs text-muted">
                        {r.answers ? "Answers" : "Does not answer"}
                        {r.site ? `, site ${r.site}` : ""}
                      </span>
                    </span>
                  </div>
                  {info && (
                    <p className="text-xs text-muted">
                      {info.does} If its holder is down: {info.down}
                    </p>
                  )}
                </li>
              );
            })}
          </ul>
        </div>
      )}
      {data && (
        <MoveRolesDialog
          deviceId={deviceId}
          data={data}
          open={moving}
          onClose={(changed) => {
            setMoving(false);
            if (changed) void client.invalidateQueries({ queryKey: ["winmod", deviceId] });
          }}
        />
      )}
    </Card>
  );
}

function MoveRolesDialog({ deviceId, data, open, onClose }: { deviceId: string; data: DirectoryRoles; open: boolean; onClose: (changed: boolean) => void }) {
  const run = useWinmod(deviceId);
  const [picked, setPicked] = useState<string[]>([]);
  const [target, setTarget] = useState("");
  const chosen = data.roles.filter((r) => picked.includes(r.role));
  // A domain's role stays in the domain; a forest's role may go to any domain. A controller that holds a chosen role is no target.
  const domainOnly = chosen.some((r) => !ROLES[r.role]?.forestWide);
  const targets = data.controllers.filter((c) => (!domainOnly || same(c.domain, data.domain)) && !chosen.some((r) => same(r.holder, c.name)));
  const to = targets.find((c) => c.name === target);
  const close = (changed: boolean) => {
    setPicked([]);
    setTarget("");
    onClose(changed);
  };
  return (
    <ActionDialog<{ after: string }>
      open={open}
      title="Move roles"
      description="Transfers the roles you pick from their holders to another controller. Both must be online."
      verb="Move roles"
      danger
      confirmWord={to ? short(to.name) : undefined}
      ready={chosen.length > 0 && to !== undefined}
      submit={() => run("fsmo_move", { roles: picked.join(","), target }, confirmFor("fsmo_move", target))}
      done={(r) => <Done>{r.data?.after ? `Now: ${r.data.after}.` : "Done."}</Done>}
      onClose={close}
    >
      <fieldset className="flex flex-col gap-1 text-sm">
        <legend className="mb-1 font-medium">Roles</legend>
        {data.roles.map((r) => (
          <label key={r.role} className="flex items-center gap-2">
            <input
              type="checkbox"
              checked={picked.includes(r.role)}
              disabled={!r.answers}
              onChange={(e) => setPicked(e.target.checked ? [...picked, r.role] : picked.filter((x) => x !== r.role))}
            />
            {ROLES[r.role]?.name ?? r.role}
            <span className="text-xs text-muted">{r.answers ? `on ${short(r.holder)}` : `${short(r.holder)} does not answer`}</span>
          </label>
        ))}
      </fieldset>
      <SelectField label="Move to" value={to ? target : ""} onChange={(e) => setTarget(e.target.value)}>
        <option value="">Choose a controller</option>
        {targets.map((c) => (
          <option key={c.name} value={c.name}>
            {c.name}
            {c.site ? ` (${c.site})` : ""}
          </option>
        ))}
      </SelectField>
      {to && chosen.length > 0 && (
        <ul className="text-sm">
          {chosen.map((r) => (
            <li key={r.role}>
              {ROLES[r.role]?.name ?? r.role}: from {r.holder} to {to.name}
            </li>
          ))}
        </ul>
      )}
      {to && picked.includes("infrastructure") && data.multiDomain && to.globalCatalog && !data.allGlobalCatalog && (
        <Alert tone="warn">
          {short(to.name)} is a Global Catalog and not every controller of this domain is. The Infrastructure master would then miss changes to
          members from other domains. Pick a controller that is not a Global Catalog, or make every controller one.
        </Alert>
      )}
      <p className="text-xs text-muted">
        The move uses the Active Directory account set on the Credentials tab of the organization or the site; this controller&apos;s own
        account may not move roles. That account needs Domain Admins, Enterprise Admins for the Domain naming master and Schema Admins for
        the Schema master.
      </p>
      <p className="text-xs text-muted">
        A holder that is gone for good is not moved from here: its role has to be seized by hand, and that computer must never come back online.
        See Microsoft&apos;s guidance on seizing operations master roles first.
      </p>
    </ActionDialog>
  );
}
