import { useState, type ReactNode } from "react";
import { Alert, SelectField, TextField } from "../../../../../components/ui";
import { ActionDialog, Done } from "../ActionDialog";
import { confirmFor, useWinmod } from "../useWinmod";
import type { AdSite, AdSiteLink, AdSites, AdSubnet } from "./types";

/** Which change the person asked for, and on what. */
export type SiteAsk =
  | { kind: "site_create" }
  | { kind: "site_rename"; site: AdSite }
  | { kind: "site_delete"; site: AdSite }
  | { kind: "subnet_create" }
  | { kind: "subnet_set_site"; subnet: AdSubnet }
  | { kind: "subnet_delete"; subnet: AdSubnet }
  | { kind: "sitelink_set"; link: AdSiteLink };

const SITE_NAME = /^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/;
const DEFAULT_LINK = "DEFAULTIPSITELINK";

const Forest = () => <Alert tone="warn">This changes the whole forest: every domain and every domain controller in it.</Alert>;

interface Props {
  deviceId: string;
  data: AdSites;
  onClose: (changed: boolean) => void;
}

/** One action of the module, with the forest-wide warning and the typed confirmation of its subject. */
function Change({ deviceId, action, subject, params, title, verb, danger, ready, onClose, children }: {
  deviceId: string;
  action: string;
  subject: string;
  params: Record<string, unknown>;
  title: string;
  verb: string;
  danger?: boolean;
  ready?: boolean;
  onClose: (changed: boolean) => void;
  children?: ReactNode;
}) {
  const run = useWinmod(deviceId);
  return (
    <ActionDialog
      open
      title={title}
      verb={verb}
      danger={danger}
      ready={ready}
      confirmWord={subject}
      submit={() => run(action, params, confirmFor(action, subject))}
      done={() => <Done />}
      onClose={onClose}
    >
      <Forest />
      {children}
    </ActionDialog>
  );
}

function SitePicker({ sites, value, onChange }: { sites: AdSite[]; value: string; onChange: (v: string) => void }) {
  return (
    <SelectField label="Site" value={value} onChange={(e) => onChange(e.target.value)}>
      <option value="">Choose a site</option>
      {sites.map((s) => (
        <option key={s.name} value={s.name}>
          {s.name}
        </option>
      ))}
    </SelectField>
  );
}

function CreateSite({ deviceId, data, onClose }: Props) {
  const [name, setName] = useState("");
  const [link, setLink] = useState((data.links.find((l) => l.name === DEFAULT_LINK) ?? data.links[0])?.name ?? "");
  return (
    <Change deviceId={deviceId} action="site_create" subject={name} params={{ name, link }} title="Create a site" verb="Create site" ready={SITE_NAME.test(name) && link !== ""} onClose={onClose}>
      <TextField label="Name" hint="Letters, digits and hyphens." value={name} onChange={(e) => setName(e.target.value)} maxLength={63} autoComplete="off" />
      <SelectField label="Site link" hint="The new site replicates over this link." value={link} onChange={(e) => setLink(e.target.value)}>
        {data.links.map((l) => (
          <option key={l.name} value={l.name}>
            {l.name}
          </option>
        ))}
      </SelectField>
    </Change>
  );
}

function RenameSite({ deviceId, site, onClose }: Props & { site: AdSite }) {
  const [newName, setNewName] = useState("");
  return (
    <Change deviceId={deviceId} action="site_rename" subject={site.name} params={{ name: site.name, newName }} title={`Rename ${site.name}`} verb="Rename site" ready={SITE_NAME.test(newName)} onClose={onClose}>
      <TextField label="New name" hint="Letters, digits and hyphens." value={newName} onChange={(e) => setNewName(e.target.value)} maxLength={63} autoComplete="off" />
    </Change>
  );
}

function CreateSubnet({ deviceId, data, onClose }: Props) {
  const [cidr, setCidr] = useState("");
  const [site, setSite] = useState("");
  const [location, setLocation] = useState("");
  const c = cidr.trim();
  return (
    <Change
      deviceId={deviceId}
      action="subnet_create"
      subject={c}
      params={{ cidr: c, site, ...(location.trim() ? { location: location.trim() } : {}) }}
      title="Create a subnet"
      verb="Create subnet"
      ready={c.includes("/") && site !== ""}
      onClose={onClose}
    >
      <TextField label="Subnet" hint="Network address and prefix length, such as 198.51.100.0/24." value={cidr} onChange={(e) => setCidr(e.target.value)} maxLength={49} autoComplete="off" />
      <SitePicker sites={data.sites} value={site} onChange={setSite} />
      <TextField label="Location (optional)" value={location} onChange={(e) => setLocation(e.target.value)} maxLength={128} />
    </Change>
  );
}

function MoveSubnet({ deviceId, data, subnet, onClose }: Props & { subnet: AdSubnet }) {
  const [site, setSite] = useState("");
  return (
    <Change deviceId={deviceId} action="subnet_set_site" subject={subnet.name} params={{ cidr: subnet.name, site }} title={`Move ${subnet.name} to another site`} verb="Move subnet" ready={site !== ""} onClose={onClose}>
      <SitePicker sites={data.sites.filter((s) => s.name !== subnet.site)} value={site} onChange={setSite} />
    </Change>
  );
}

function ChangeLink({ deviceId, data, link, onClose }: Props & { link: AdSiteLink }) {
  const [cost, setCost] = useState(link.cost === null ? "" : String(link.cost));
  const [every, setEvery] = useState(link.intervalMinutes === null ? "" : String(link.intervalMinutes));
  const [sites, setSites] = useState(link.sites);
  const whole = (v: string, min: number, max: number) => /^\d+$/.test(v) && Number(v) >= min && Number(v) <= max;
  const costChanged = cost !== "" && Number(cost) !== link.cost;
  const everyChanged = every !== "" && Number(every) !== link.intervalMinutes;
  const sitesChanged = sites.length !== link.sites.length || sites.some((s) => !link.sites.includes(s));
  const costOk = !costChanged || whole(cost, 1, 99999);
  const everyOk = !everyChanged || (whole(every, 15, 10080) && Number(every) % 15 === 0);
  const sitesOk = !sitesChanged || sites.length >= 2;
  return (
    <Change
      deviceId={deviceId}
      action="sitelink_set"
      subject={link.name}
      params={{
        link: link.name,
        ...(costChanged ? { cost: Number(cost) } : {}),
        ...(everyChanged ? { intervalMinutes: Number(every) } : {}),
        ...(sitesChanged ? { sites: sites.join(",") } : {}),
      }}
      title={`Change ${link.name}`}
      verb="Change link"
      ready={(costChanged || everyChanged || sitesChanged) && costOk && everyOk && sitesOk}
      onClose={onClose}
    >
      <TextField label="Cost" hint="A lower cost is preferred." type="number" min={1} max={99999} value={cost} onChange={(e) => setCost(e.target.value)} error={costOk ? null : "Use 1 to 99999."} />
      <TextField label="Replicate every (minutes)" type="number" min={15} max={10080} step={15} value={every} onChange={(e) => setEvery(e.target.value)} error={everyOk ? null : "Use 15 to 10080, in steps of 15."} />
      <fieldset className="flex flex-col gap-1 text-sm">
        <legend className="text-xs text-muted">Sites joined by this link</legend>
        {data.sites.map((s) => (
          <label key={s.name} className="flex items-center gap-2">
            <input type="checkbox" checked={sites.includes(s.name)} onChange={(e) => setSites((old) => (e.target.checked ? [...old, s.name] : old.filter((n) => n !== s.name)))} />
            {s.name}
          </label>
        ))}
        {!sitesOk && <span className="text-xs text-danger">A site link joins at least two sites.</span>}
      </fieldset>
    </Change>
  );
}

/** The dialog of the change asked for; nothing when none is. */
export function SiteDialog({ ask, ...props }: Props & { ask: SiteAsk | null }) {
  if (!ask) return null;
  switch (ask.kind) {
    case "site_create":
      return <CreateSite {...props} />;
    case "site_rename":
      return <RenameSite {...props} site={ask.site} />;
    case "site_delete":
      return (
        <Change deviceId={props.deviceId} action="site_delete" subject={ask.site.name} params={{ name: ask.site.name }} title={`Delete ${ask.site.name}`} verb="Delete site" danger onClose={props.onClose}>
          <p className="text-sm">The site is removed from its site links. A site with domain controllers or subnets is not deleted.</p>
        </Change>
      );
    case "subnet_create":
      return <CreateSubnet {...props} />;
    case "subnet_set_site":
      return <MoveSubnet {...props} subnet={ask.subnet} />;
    case "subnet_delete":
      return (
        <Change deviceId={props.deviceId} action="subnet_delete" subject={ask.subnet.name} params={{ cidr: ask.subnet.name }} title={`Delete ${ask.subnet.name}`} verb="Delete subnet" danger onClose={props.onClose}>
          <p className="text-sm">Computers in this range are no longer placed in a site by it.</p>
        </Change>
      );
    case "sitelink_set":
      return <ChangeLink {...props} link={ask.link} />;
  }
}
