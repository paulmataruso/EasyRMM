import { useEffect, useId, useMemo, useRef, useState } from "react";
import { Link, useNavigate } from "react-router";
import { ArrowDown, ArrowUp, ArrowUpDown, Monitor, MoveRight, Plus, Power, ScanSearch, Tag as TagIcon, Trash2, Users } from "lucide-react";
import { useApi, useList, usePrefetch } from "../../api/hooks";
import type { Device, RemoteAccessStatus } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { AlertBubble, useAlertCountsByDevice } from "../../components/AlertBubble";
import { GroupSelect, OrganizationSelect, SearchInput, SiteSelect } from "../../components/Filters";
import { DeviceStatusBadge } from "../../components/StatusBadges";
import { Alert, Button, buttonClasses, EmptyState, ErrorState, Field, IconButton, PageHeader, Select, Spinner, TableWrap, Toolbar } from "../../components/ui";
import { formatDateTime, formatRelative, plural } from "../../lib/format";
import { useRowKeys } from "../../lib/rowKeys";
import { useUrlState } from "../../lib/urlState";
import { MoveDialog } from "../../nav/MoveDialog";
import { endDrag, startDrag } from "../../nav/move";
import { DiskHealthCell } from "./DeviceDisks";
import { deviceDiskHealth, DISK_FILTERS } from "./diskHealthText";
import { HardwareHealthCell } from "./DeviceHardwareHealth";
import { HardeningCell } from "./hardeningParts";
import { PatchingAgentCell, PatchingAgentSelect, patchingMissing } from "./patchingAgent";
import { PostureCell } from "./PosturePanel";
import { POSTURE_FILTERS } from "./postureText";
import { FILTERS } from "./hardeningText";
import { LeftBehindNotice } from "./leftBehind";
import { RestartDialog } from "../patching/PatchDialogs";
import { ForceRestartDialog } from "../patching/ForceRestartDialog";
import { BulkHardeningCheckDialog } from "./BulkHardeningCheckDialog";
import { BulkTagDialog } from "./BulkTagDialog";
import { BulkRemoveDialog } from "./BulkRemoveDialog";
import { BulkChangeDialog } from "./registry/BulkChangeDialog";
import { platformName } from "./platform";
import { BackupCell, BackupSelect, ComplianceCell, DefenderCell, DefenderSelect } from "./SecurityColumns";

/** The server's cap on one list response (devices.MaxList). */
const MAX_DEVICES = 5000;

export function DevicesPage() {
  const { can } = useAuth();
  const url = useUrlState();
  const navigate = useNavigate();
  const prefetch = usePrefetch();
  const tableRef = useRef<HTMLDivElement>(null);
  const search = url.get("q");
  const organizationId = url.get("organizationId");
  const siteId = url.get("siteId");
  const groupId = url.get("groupId");
  const status = url.get("status");
  const hardening = url.get("hardening");
  const diskHealth = url.get("diskHealth");
  const hardwareHealth = url.get("hardwareHealth");
  const compliance = url.get("compliance");
  const posture = url.get("posture");
  const defender = url.get("defender");
  const backup = url.get("backup");
  const settings = url.get("settings");
  const patchingAgent = url.get("patchingAgent");
  const sort = parseSort(url.get("sort"));
  const filtered = Boolean(search || organizationId || siteId || groupId || status || hardening || diskHealth || hardwareHealth || compliance || posture || defender || backup || settings || patchingAgent);

  const params = {
    q: search || undefined,
    organizationId: organizationId || undefined,
    siteId: siteId || undefined,
    groupId: groupId || undefined,
    status: status || undefined,
    hardening: hardening || undefined,
    diskHealth: diskHealth || undefined,
    hardwareHealth: hardwareHealth || undefined,
    compliance: compliance || undefined,
    posture: posture || undefined,
    defender: defender || undefined,
    backup: backup || undefined,
    settings: settings || undefined,
    patchingAgent: patchingAgent || undefined,
  };
  const list = useList<Device>("/devices", params, { refetchInterval: 30_000, keepPrevious: true });
  const alertCounts = useAlertCountsByDevice();
  // The server lists by name; sorting by disk health keeps that order among devices with the same label.
  const devices = useMemo(() => sortDevices(list.items, sort), [list.items, sort]);
  const canEnroll = can("enrollment.manage");
  // Devices can be moved to another group, site or organization: dragged onto the sidebar's tree, or with Move to…
  // (ADR-0069). A row is dragged with the others chosen with it.
  const canMove = can("device.edit");
  // Restarting and tagging go through patching (patch.manage; tags also need the right to change them).
  const canPatch = can("patch.manage");
  const canCheckHardening = can("script.run");
  const canPick = canMove || canPatch || can("registry.edit") || canCheckHardening || can("device.retire");
  const [chosen, setChosen] = useState<Set<string>>(new Set());
  const [moving, setMoving] = useState<Device[] | null>(null);
  const [restarting, setRestarting] = useState(false);
  const [forcing, setForcing] = useState(false);
  const [tagging, setTagging] = useState(false);
  const [registering, setRegistering] = useState(false);
  const [hardening2, setHardening2] = useState(false);
  const [removing, setRemoving] = useState(false);
  // The registry editor's bulk change (ADR-0067): for those who may edit the registry somewhere; each device is checked.
  const canRegistry = can("registry.edit");
  useEffect(() => {
    setChosen((prev) => {
      const ids = new Set(list.items.map((d) => d.id));
      const next = new Set([...prev].filter((id) => ids.has(id)));
      return next.size === prev.size ? prev : next;
    });
  }, [list.items]);
  const toggle = (id: string, on: boolean) =>
    setChosen((prev) => {
      const next = new Set(prev);
      if (on) next.add(id);
      else next.delete(id);
      return next;
    });
  const picked = devices.filter((d) => chosen.has(d.id));
  // Removing a device (ADR-0050): the ones the person may remove; each is checked again by the server.
  const removable = picked.filter((d) => d.canRemove);
  const addLink = (
    <Link to={siteId ? `/devices/add?siteId=${encodeURIComponent(siteId)}` : "/devices/add"} className={buttonClasses("primary")}>
      <Plus className="size-4" aria-hidden />
      Add devices
    </Link>
  );

  useRowKeys(tableRef, (link) => link.dataset.id && prefetch(`/devices/${link.dataset.id}`));
  // Hardening covers Linux (ADR-0051): its column shows when the list has a Linux device.
  const linux = list.items.some((d) => d.platform === "linux");
  // Disk health comes from the EasyRMM agent (ADR-0065): its column shows when the list has a device with one, or when
  // it filters or sorts by it.
  // Security posture (ADR-0082) shows when the list has a device it covers, or when it filters by it.
  // The both-agents column shows when a device lacks its patching agent, or when the list filters by it.
  const showPatchingAgent = Boolean(patchingAgent) || list.items.some((d) => patchingMissing(d.patchingAgent));
  const showPosture = Boolean(posture) || list.items.some((d) => d.posture !== null);
  // Compliance, Defender and backup show when the list has a device with one, or when it filters by it.
  const showCompliance = Boolean(compliance) || list.items.some((d) => d.compliance !== null);
  const showDefender = Boolean(defender) || list.items.some((d) => d.defender !== null);
  const showBackup = Boolean(backup) || list.items.some((d) => d.backup !== null);
  const showHardwareHealth = Boolean(hardwareHealth) || list.items.some((d) => d.hardwareHealth !== null);
  const showDiskHealth = Boolean(diskHealth) || sort !== null || list.items.some((d) => d.agent !== null || d.diskHealth !== null);

  return (
    <>
      <PageHeader
        title="Devices"
        subtitle="Computers in the organizations you support. Status refreshes every 30 seconds."
        actions={canEnroll ? addLink : undefined}
      />
      <RemoteAccessWarning />
      <LeftBehindNotice />
      <Toolbar>
        <SearchInput value={search} onChange={(v) => url.set({ q: v })} placeholder="Name or hostname" className="max-w-xs" />
        <OrganizationSelect value={organizationId} onChange={(v) => url.set({ organizationId: v, siteId: null, groupId: null })} />
        <SiteSelect organizationId={organizationId} value={siteId} onChange={(v) => url.set({ siteId: v, groupId: null })} />
        <GroupSelect siteId={siteId} value={groupId} onChange={(v) => url.set({ groupId: v })} />
        <StatusSelect value={status} onChange={(v) => url.set({ status: v })} />
        <HardeningSelect value={hardening} onChange={(v) => url.set({ hardening: v })} />
        <SettingsSelect value={settings} onChange={(v) => url.set({ settings: v })} />
        <PatchingAgentSelect value={patchingAgent} onChange={(v) => url.set({ patchingAgent: v })} />
        <PostureSelect value={posture} onChange={(v) => url.set({ posture: v })} />
        <DiskHealthSelect value={diskHealth} onChange={(v) => url.set({ diskHealth: v })} />
        <HardwareHealthSelect value={hardwareHealth} onChange={(v) => url.set({ hardwareHealth: v })} />
        {can("defender.view") && <DefenderSelect value={defender} onChange={(v) => url.set({ defender: v })} />}
        {can("backup.view") && <BackupSelect value={backup} onChange={(v) => url.set({ backup: v })} />}
        {can("compliance.view") && <ComplianceSelect value={compliance} onChange={(v) => url.set({ compliance: v })} />}
        {picked.length > 0 && (
          <Button icon={<MoveRight className="size-4" aria-hidden />} onClick={() => setMoving(picked)}>
            Move {plural(picked.length, "device")} to…
          </Button>
        )}
        {removable.length > 0 && (
          <Button icon={<Trash2 className="size-4" aria-hidden />} onClick={() => setRemoving(true)}>
            Remove {plural(removable.length, "device")}…
          </Button>
        )}
        {canRegistry && picked.length > 0 && (
          <Button icon={<Users className="size-4" aria-hidden />} onClick={() => setRegistering(true)}>
            Change registry on {plural(picked.length, "device")}
          </Button>
        )}
        {canCheckHardening && picked.length > 0 && (
          <Button icon={<ScanSearch className="size-4" aria-hidden />} onClick={() => setHardening2(true)}>
            Check hardening on {plural(picked.length, "device")}
          </Button>
        )}
        {canPatch && picked.length > 0 && (
          <>
            <Button icon={<Power className="size-4" aria-hidden />} onClick={() => setRestarting(true)}>
              Restart {plural(picked.length, "device")}
            </Button>
            {can("patch.force_restart") && (
              <Button icon={<Power className="size-4" aria-hidden />} onClick={() => setForcing(true)}>
                Restart {plural(picked.length, "device")} now…
              </Button>
            )}
            <Button icon={<TagIcon className="size-4" aria-hidden />} onClick={() => setTagging(true)}>
              Tag {plural(picked.length, "device")}
            </Button>
          </>
        )}
      </Toolbar>
      <RestartDialog open={restarting} onClose={() => setRestarting(false)} devices={picked} pendingOnly={false} onDone={() => setChosen(new Set())} />
      {registering && <BulkChangeDialog open onClose={() => setRegistering(false)} targets={[{ kind: "devices", devices: picked }]} />}
      {hardening2 && <BulkHardeningCheckDialog open onClose={() => setHardening2(false)} devices={picked} onDone={() => setChosen(new Set())} />}
      <BulkRemoveDialog
        open={removing}
        onClose={() => setRemoving(false)}
        devices={removable}
        skipped={picked.length - removable.length}
        onDone={() => setChosen(new Set())}
      />
      <ForceRestartDialog open={forcing} onClose={() => setForcing(false)} devices={picked} onDone={() => setChosen(new Set())} />
      <BulkTagDialog open={tagging} onClose={() => setTagging(false)} devices={picked} onDone={() => setChosen(new Set())} />
      <MoveDialog devices={moving ?? []} open={moving !== null} onClose={() => setMoving(null)} onMoved={() => setChosen(new Set())} />

      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : list.items.length === 0 ? (
        <EmptyState
          title={filtered ? "No devices match these filters" : "No devices yet"}
          icon={<Monitor className="size-8" aria-hidden />}
          action={!filtered && canEnroll ? addLink : undefined}
        >
          {!filtered &&
            (canEnroll
              ? "Install the EasyRMM agent on a computer with a deployment token, and it appears here in the token's site."
              : "A device appears here once the EasyRMM agent is installed on it. Ask an administrator who manages enrollment for a deployment token.")}
        </EmptyState>
      ) : (
        <>
          <TableWrap>
            <div ref={tableRef}>
              <table className="table-base">
                <thead>
                  <tr>
                    {canPick && (
                      <th className="w-10">
                        <input
                          type="checkbox"
                          aria-label="Choose every device in the list"
                          checked={devices.length > 0 && picked.length === devices.length}
                          onChange={(e) => setChosen(e.target.checked ? new Set(devices.map((d) => d.id)) : new Set())}
                        />
                      </th>
                    )}
                    <th>Name</th>
                    <th>Status</th>
                    <th className="hidden md:table-cell">Organization / site</th>
                    <th className="hidden lg:table-cell">Operating system</th>
                    <th className="hidden sm:table-cell">Last seen</th>
                    <th className="hidden xl:table-cell">Server</th>
                    {showDiskHealth && (
                      <th className="hidden lg:table-cell" aria-sort={sort === "worst" ? "ascending" : sort === "best" ? "descending" : "none"}>
                        <SortButton sort={sort} onChange={(next) => url.set({ sort: next })} />
                      </th>
                    )}
                    {showHardwareHealth && <th className="hidden lg:table-cell">Hardware</th>}
                    {showPatchingAgent && <th className="hidden lg:table-cell">Patching agent</th>}
                    {showPosture && <th className="hidden lg:table-cell">Security</th>}
                    {showCompliance && <th className="hidden lg:table-cell">Compliance</th>}
                    {showDefender && <th className="hidden lg:table-cell">Defender</th>}
                    {showBackup && <th className="hidden lg:table-cell">Backup</th>}
                    {linux && <th className="hidden lg:table-cell">Hardening</th>}
                    {canMove && (
                      <th className="w-10">
                        <span className="sr-only">Move</span>
                      </th>
                    )}
                  </tr>
                </thead>
                <tbody>
                  {devices.map((d) => (
                    <tr
                      key={d.id}
                      className="cursor-pointer"
                      onClick={() => navigate(`/devices/${d.id}`)}
                      onMouseEnter={() => prefetch(`/devices/${d.id}`)}
                      draggable={canMove}
                      onDragStart={canMove ? (e) => startDrag(e.dataTransfer, chosen.has(d.id) ? picked : [d]) : undefined}
                      onDragEnd={canMove ? endDrag : undefined}
                    >
                      {canPick && (
                        <td onClick={(e) => e.stopPropagation()}>
                          <input type="checkbox" aria-label={`Choose ${d.name}`} checked={chosen.has(d.id)} onChange={(e) => toggle(d.id, e.target.checked)} />
                        </td>
                      )}
                      <td>
                        <Link
                          to={`/devices/${d.id}`}
                          className="rounded-sm font-medium hover:text-accent"
                          data-row-link
                          data-id={d.id}
                          onClick={(e) => e.stopPropagation()}
                          onFocus={() => prefetch(`/devices/${d.id}`)}
                        >
                          {d.name}
                        </Link>
                        <AlertBubble count={alertCounts.get(d.id)} />
                        {d.hostname && d.hostname.toLowerCase() !== d.name.toLowerCase() && <p className="max-w-52 truncate text-xs text-muted">{d.hostname}</p>}
                        <p className="max-w-52 truncate text-xs text-muted md:hidden">
                          {d.organizationName} / {d.siteName}
                        </p>
                      </td>
                      <td>
                        <DeviceStatusBadge device={d} />
                      </td>
                      <td className="hidden max-w-72 truncate md:table-cell">
                        {d.organizationName} <span className="text-subtle">/</span> {d.siteName}
                      </td>
                      <td className="hidden max-w-72 truncate text-muted lg:table-cell" title={d.osDescription || undefined}>
                        {d.osDescription || platformName(d.platform)}
                      </td>
                      <td className="hidden whitespace-nowrap text-muted sm:table-cell" title={formatDateTime(d.lastSeenAt)}>
                        {d.replaced ? "Replaced" : d.online ? "Now" : formatRelative(d.lastSeenAt)}
                      </td>
                      <td className="hidden max-w-52 truncate text-muted xl:table-cell" title="The address the agent last reached the server on">
                        {d.agent?.server ? d.agent.server.replace(/^https:\/\//, "") : "—"}
                      </td>
                      {showDiskHealth && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <DiskHealthCell device={d} />
                        </td>
                      )}
                      {showHardwareHealth && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <HardwareHealthCell device={d} />
                        </td>
                      )}
                      {showPatchingAgent && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <PatchingAgentCell device={d} />
                        </td>
                      )}
                      {showPosture && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <PostureCell posture={d.posture} />
                        </td>
                      )}
                      {showCompliance && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <ComplianceCell device={d} />
                        </td>
                      )}
                      {showDefender && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <DefenderCell device={d} />
                        </td>
                      )}
                      {showBackup && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <BackupCell device={d} />
                        </td>
                      )}
                      {linux && (
                        <td className="hidden whitespace-nowrap lg:table-cell">
                          <HardeningCell device={d} />
                        </td>
                      )}
                      {canMove && (
                        <td className="text-right" onClick={(e) => e.stopPropagation()}>
                          <IconButton label={`Move ${d.name} to…`} onClick={() => setMoving([d])}>
                            <MoveRight className="size-4" aria-hidden />
                          </IconButton>
                        </td>
                      )}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </TableWrap>
          <p className="mt-2 text-xs text-muted">
            {list.items.length >= MAX_DEVICES
              ? `Showing the first ${plural(list.items.length, "device")}; filter to narrow the list`
              : `${plural(list.items.length, "device")}, ${list.items.filter((d) => d.online).length.toLocaleString()} online`}
            <span className="hidden sm:inline">
              . Press <kbd>j</kbd> and <kbd>k</kbd> to move between rows, <kbd>/</kbd> to search.
            </span>
          </p>
        </>
      )}
    </>
  );
}

/** Tells administrators when MeshCentral cannot be reached; everyone else finds out when a session cannot start. */
export function RemoteAccessWarning() {
  const { can, session } = useAuth();
  const enabled = can("settings.manage") && session?.features.remoteAccess === true;
  const status = useApi<RemoteAccessStatus>(enabled ? "/remote-access/status" : null, undefined, { refetchInterval: 60_000 });
  if (!status.data || status.data.connected) return null;
  return (
    <Alert tone="warn" title="Remote access is unavailable" className="mb-4">
      EasyRMM cannot reach MeshCentral, so remote sessions cannot start and remote-access status may be out of date.{" "}
      <Link to="/settings?tab=remote" className="font-medium text-accent hover:underline">
        View details
      </Link>
    </Alert>
  );
}

/** Linux devices by what their hardening checks found (ADR-0051), so drift across a fleet shows. */
function HardeningSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Hardening" htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any hardening</option>
        {FILTERS.map((f) => (
          <option key={f.value} value={f.value}>
            {f.label}
          </option>
        ))}
      </Select>
    </Field>
  );
}

/** Devices by whether they meet their security policy: hardening, patching and compliance results judged as one (ADR-0082). */
function PostureSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Security" htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any security</option>
        {POSTURE_FILTERS.map((f) => (
          <option key={f.value} value={f.value}>
            {f.label}
          </option>
        ))}
      </Select>
    </Field>
  );
}

/** Devices whose agent has not applied the settings sent to it (ADR-0058, slice 3). */
function SettingsSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Agent settings" htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any settings</option>
        <option value="not_applied">Settings not applied</option>
      </Select>
    </Field>
  );
}

/** Devices with a stored compliance result that does not meet (ADR-0078, section 7); on a group's list too. */
function ComplianceSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Compliance" htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any compliance</option>
        <option value="failing">Failing</option>
      </Select>
    </Field>
  );
}

/** Devices by their disks' health (ADR-0065). Unavailable and Unsupported find a device with any disk in that state. */
function DiskHealthSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Disk health" htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any disk health</option>
        {DISK_FILTERS.map((f) => (
          <option key={f.value} value={f.value}>
            {f.label}
          </option>
        ))}
      </Select>
    </Field>
  );
}

/** Devices by the health of the rest of their hardware (ADR-0065): batteries, memory errors, sensors, power supplies, RAID.
 * Unavailable and Unsupported find a device with any item in that state. */
function HardwareHealthSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Hardware health" htmlFor={id} className="min-w-40">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any hardware health</option>
        {DISK_FILTERS.map((f) => (
          <option key={f.value} value={f.value}>
            {f.label}
          </option>
        ))}
      </Select>
    </Field>
  );
}

/** The list's order by disk health: worst first, best first, or none (by name). */
type DiskSort = "worst" | "best" | null;

/** ?sort=diskHealth lists the worst first; ?sort=-diskHealth the best. */
function parseSort(v: string): DiskSort {
  return v === "diskHealth" ? "worst" : v === "-diskHealth" ? "best" : null;
}

/** Devices by their disk health's rank (failing, warning, unknown, unavailable, healthy, unsupported, not reported),
 * keeping the server's order by name among equals. */
export function sortDevices(items: Device[], sort: DiskSort): Device[] {
  if (!sort) return items;
  const sign = sort === "worst" ? 1 : -1;
  return [...items].sort((a, b) => sign * (deviceDiskHealth(a.diskHealth).rank - deviceDiskHealth(b.diskHealth).rank));
}

/** The disk health column's header: each press goes from the name's order to worst first, best first, and back. */
function SortButton({ sort, onChange }: { sort: DiskSort; onChange: (next: string | null) => void }) {
  const next = sort === null ? "diskHealth" : sort === "worst" ? "-diskHealth" : null;
  const Icon = sort === "worst" ? ArrowDown : sort === "best" ? ArrowUp : ArrowUpDown;
  return (
    <button
      type="button"
      onClick={() => onChange(next)}
      title={next === "diskHealth" ? "Sort by disk health, worst first" : next === "-diskHealth" ? "Sort by disk health, best first" : "Sort by name"}
      className="inline-flex items-center gap-1 rounded-sm font-[inherit] hover:text-fg"
    >
      Disk health
      <Icon className="size-3.5" aria-hidden />
    </button>
  );
}

function StatusSelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <Field label="Status" htmlFor={id} className="min-w-32">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">Any status</option>
        <option value="online">Online</option>
        <option value="offline">Offline</option>
      </Select>
    </Field>
  );
}
