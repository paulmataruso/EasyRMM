import { useState } from "react";
import { MoreHorizontal } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Badge, Button, EmptyState, IconButton, InlineError, SelectField, TableWrap, TextField, Toolbar } from "../../../../../components/ui";
import { formatDuration, formatNumber, formatSize } from "../../../../../lib/format";
import { useUrlState } from "../../../../../lib/urlState";
import { RowMenu, type RowMenuItem } from "../../../../../nav/RowMenu";
import { useDebounced } from "../../../../../nav/useDebounced";
import { SkeletonTable } from "../../skeletons";
import { LinkBadge } from "../links/GuestLinkDialog";
import { useHostGuests, type GuestLink } from "../links/links";
import { useWinmodRead } from "../../winmod";
import { refusalText } from "../refusals";
import type { VmPage, VmRow } from "../types";
import { VM_TOOLBAR, actionBlock, bulkActions, hasBulkActions, vmActions, type VmAction } from "../vmRegistry";
import { prefetchConsoleInfo } from "../access/actions";
import { OFFLINE_REASON } from "./parts";
import { STATE_FILTERS, enumText, stateTone, vmNote } from "./vmText";
import { VmDetailPage } from "./VmDetailPage";

/** How long the search box holds still before the list is asked again (ADR-0099 section 3). */
export const SEARCH_DEBOUNCE_MS = 500;
export const PAGE_SIZE = 50;

interface Open {
  vm: VmRow;
  anchor: HTMLElement;
}

/** The virtual machines of the host: a paged list with a search and a state filter, and one menu per row. */
export function Machines({ device }: { device: Device }) {
  const url = useUrlState();
  const vmId = url.get("vm");
  if (vmId) return <VmDetailPage key={vmId} device={device} vmId={vmId} />;
  return <VmList device={device} />;
}

function VmList({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const url = useUrlState();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const can = (p: Parameters<typeof canAt>[0]) => canAt(p, at);
  const [text, setText] = useState("");
  const [state, setState] = useState("all");
  const match = useDebounced(text.trim(), SEARCH_DEBOUNCE_MS);
  // The cursors of the pages shown: the first page has none. A change of filter starts again from the first.
  const [cursors, setCursors] = useState<(string | null)[]>([null]);
  const [menu, setMenu] = useState<Open | null>(null);
  const [active, setActive] = useState<{ action: VmAction; vm: VmRow; vms?: VmRow[] } | null>(null);
  const [toolbar, setToolbar] = useState<string | null>(null);
  const [selected, setSelected] = useState<Map<string, VmRow>>(new Map());
  const filterKey = `${match}|${state}`;
  const [shownFor, setShownFor] = useState(filterKey);
  if (shownFor !== filterKey) {
    setShownFor(filterKey);
    setCursors([null]);
    setSelected(new Map());
  }
  // The links of the host's VMs, for the list's EasyRMM device column. A person who may not see Hyper-V here reads nothing.
  const guests = useHostGuests(device.id, can("hyperv.view"));
  const links = new Map((guests.data?.items ?? []).map((l) => [l.vmId, l]));
  const first = useWinmodRead<VmPage>(device.id, "hyperv.vm_list", params(null, match, state));
  const last = cursors.at(-1) ?? null;
  const lastPage = useWinmodRead<VmPage>(device.id, "hyperv.vm_list", params(last, match, state), last !== null);
  const next = last === null ? (first.data?.data?.next ?? null) : (lastPage.data?.data?.next ?? null);
  const offline = first.data?.offline === true;
  const failure = first.data?.failure ?? null;
  const bulk = bulkActions([...selected.values()], can);
  const bulkAvailable = hasBulkActions(can);
  const toolbarActions = VM_TOOLBAR.filter((a) => can(a.permission));

  const items = (vm: VmRow): RowMenuItem[] => [
    { key: "details", label: "Open details", onSelect: () => url.set({ vm: vm.id, view: null }) },
    ...vmActions(vm, can).map((a) => {
      const block = actionBlock(a, vm, device, offline, links.get(vm.id));
      return {
        key: a.key,
        label: block ? `${a.label} (${block.toLowerCase().replace(/\.$/, "")})` : a.label,
        tone: a.tone,
        disabled: block !== null,
        onSelect: () => setActive({ action: a, vm }),
      };
    }),
  ];

  if (first.isPending && !first.data) return <SkeletonTable title="Virtual machines" columns={6} rows={4} />;
  if (failure) return <InlineError error={new Error(refusalText(failure))} />;
  const page = first.data?.data ?? null;
  const filtering = match !== "" || state !== "all";

  return (
    <div className="flex flex-col gap-3">
      <Toolbar>
        <TextField
          label="Search"
          placeholder="Name starts with"
          value={text}
          onChange={(e) => setText(e.target.value)}
          className="w-56"
          autoComplete="off"
        />
        <SelectField label="State" value={state} onChange={(e) => setState(e.target.value)}>
          {STATE_FILTERS.map((f) => (
            <option key={f.value} value={f.value}>{f.label}</option>
          ))}
        </SelectField>
        <div className="ml-auto flex flex-wrap items-center gap-2">
          {toolbarActions.map((a) => (
            <Button key={a.key} variant="primary" disabled={offline} title={offline ? OFFLINE_REASON : undefined} onClick={() => setToolbar(a.key)}>
              {a.label}
            </Button>
          ))}
        </div>
      </Toolbar>
      {selected.size > 0 && (
        <div role="region" aria-label="Selected virtual machines" className="flex flex-wrap items-center gap-2 rounded-lg border border-line bg-raised px-3 py-2 text-sm">
          <span>{selected.size} selected</span>
          {bulk.map((a) => (
            <Button key={a.key} size="sm" disabled={offline} onClick={() => setActive({ action: a, vm: [...selected.values()][0] as VmRow, vms: [...selected.values()] })}>
              {a.label}
            </Button>
          ))}
          <Button size="sm" variant="ghost" onClick={() => setSelected(new Map())}>Clear</Button>
        </div>
      )}
      {page && page.total === 0 ? (
        <TableWrap>
          <EmptyState title={filtering ? "No virtual machine matches" : "No virtual machines on this host yet"}>
            {filtering ? "Change the search or the state." : toolbarActions.length > 0 ? "Create one, or import one, with the buttons above." : "Virtual machines made on this host show here."}
          </EmptyState>
        </TableWrap>
      ) : (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                {bulkAvailable && <th scope="col" className="w-8"><span className="sr-only">Select</span></th>}
                <th scope="col">Name</th>
                <th scope="col">State</th>
                <th scope="col" className="hidden sm:table-cell">CPU</th>
                <th scope="col" className="hidden md:table-cell">Memory</th>
                <th scope="col" className="hidden lg:table-cell">Uptime</th>
                <th scope="col" className="hidden xl:table-cell">EasyRMM device</th>
                <th scope="col"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            {cursors.map((c) => (
              <PageRows
                key={c ?? "first"}
                device={device}
                cursor={c}
                match={match}
                state={state}
                bulkAvailable={bulkAvailable}
                selected={selected}
                links={links}
                onSelect={(vm, on) =>
                  setSelected((m) => {
                    const n = new Map(m);
                    if (on) n.set(vm.id, vm);
                    else n.delete(vm.id);
                    return n;
                  })
                }
                onMenu={(vm, anchor) => {
                  setMenu({ vm, anchor });
                  // Warm the host's console facts while the menu is open, so a VM Console or RDP click is as fast as a reopen.
                  if (can("device.remote_desktop")) prefetchConsoleInfo(device, vm);
                }}
                onOpen={(vm) => url.set({ vm: vm.id, view: null })}
              />
            ))}
          </table>
          <div className="flex items-center justify-between gap-2 border-t border-line px-4 py-2 text-xs text-muted">
            <span>{page ? `${formatNumber(page.total)} ${page.total === 1 ? "virtual machine" : "virtual machines"}` : ""}</span>
            {next && (
              <Button size="sm" onClick={() => setCursors((c) => [...c, next])} loading={lastPage.isFetching && last !== null}>
                Load more
              </Button>
            )}
          </div>
        </TableWrap>
      )}
      {menu && <RowMenu anchor={menu.anchor} label={menu.vm.name} items={items(menu.vm)} onClose={() => setMenu(null)} />}
      {active && <active.action.dialog device={device} vm={active.vm} vms={active.vms} onClose={() => setActive(null)} />}
      {VM_TOOLBAR.map((a) => (toolbar === a.key ? <a.dialog key={a.key} device={device} onClose={() => setToolbar(null)} /> : null))}
    </div>
  );
}

function params(after: string | null, match: string, state: string): Record<string, unknown> {
  return { pageSize: PAGE_SIZE, ...(after ? { after } : {}), ...(match ? { match } : {}), ...(state !== "all" ? { state } : {}) };
}

/** One page of rows. Each page on screen is read again by itself, so a state change shows within half a minute. */
function PageRows({
  device,
  cursor,
  match,
  state,
  bulkAvailable,
  selected,
  links,
  onSelect,
  onMenu,
  onOpen,
}: {
  device: Device;
  cursor: string | null;
  match: string;
  state: string;
  bulkAvailable: boolean;
  selected: Map<string, VmRow>;
  links: Map<string, GuestLink>;
  onSelect: (vm: VmRow, on: boolean) => void;
  onMenu: (vm: VmRow, anchor: HTMLElement) => void;
  onOpen: (vm: VmRow) => void;
}) {
  const read = useWinmodRead<VmPage>(device.id, "hyperv.vm_list", params(cursor, match, state));
  const rows = read.data?.data?.items ?? [];
  return (
    <tbody>
      {rows.map((vm) => {
        const note = vmNote(vm);
        const link = links.get(vm.id);
        return (
          <tr
            key={vm.id}
            onContextMenu={(e) => {
              e.preventDefault();
              onMenu(vm, e.currentTarget);
            }}
          >
            {bulkAvailable && (
              <td>
                <input type="checkbox" aria-label={`Select ${vm.name}`} checked={selected.has(vm.id)} onChange={(e) => onSelect(vm, e.target.checked)} />
              </td>
            )}
            <td className="font-medium">
              <Button variant="ghost" size="sm" className="!h-auto !px-0 text-left font-medium text-accent hover:underline" onClick={() => onOpen(vm)}>{vm.name}</Button>
              {note && <div className="text-xs font-normal text-muted">{note}</div>}
            </td>
            <td><Badge tone={stateTone(vm.state)}>{enumText(vm.state)}</Badge></td>
            <td className="hidden sm:table-cell tabular-nums">{vm.state === "running" ? `${vm.cpuUsage}%` : `${vm.cpuCount} vCPU`}</td>
            <td className="hidden md:table-cell tabular-nums">{formatSize(vm.state === "running" ? vm.memoryAssigned : vm.memoryStartup)}{vm.dynamicMemory ? " (dynamic)" : ""}</td>
            <td className="hidden lg:table-cell tabular-nums">{vm.state === "running" ? formatDuration(vm.uptimeSeconds) : "—"}</td>
            <td className="hidden xl:table-cell">{link ? <LinkBadge link={link} /> : <span className="text-muted">—</span>}</td>
            <td className="text-right">
              <IconButton label={`Actions for ${vm.name}`} onClick={(e) => onMenu(vm, e.currentTarget)}>
                <MoreHorizontal className="size-4" aria-hidden />
              </IconButton>
            </td>
          </tr>
        );
      })}
    </tbody>
  );
}
