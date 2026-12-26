import { useId, useRef } from "react";
import { Link, useNavigate } from "react-router";
import { FileCode2, Plus } from "lucide-react";
import { useList, useOrganizations, usePrefetch, useScriptCategories } from "../../api/hooks";
import type { Script } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { DeviceScope, GroupSelect, SearchInput, SiteSelect } from "../../components/Filters";
import { buttonClasses, EmptyState, ErrorState, Field, PageHeader, Select, Spinner, TableWrap, Toolbar } from "../../components/ui";
import { formatDateTime, formatRelative, plural } from "../../lib/format";
import { FROM_PARENT } from "../../lib/leaveForm";
import { useRowKeys } from "../../lib/rowKeys";
import { useUrlState } from "../../lib/urlState";
import { DeviceScripts } from "./DeviceScripts";
import { DeviceSelect } from "./DeviceSelect";
import { FavoriteStar } from "./FavoriteStar";
import { BuiltinBadge } from "./parts";
import {
  descriptionSummary,
  formatSeconds,
  PLATFORM_NAMES,
  SCRIPT_PLATFORMS,
  SCRIPT_SOURCES,
  scriptOnPlatform,
  scriptScope,
  SHELL_NAMES,
  SOURCE_NAMES,
  type ScriptPlatform,
  type ScriptSource,
} from "./scriptText";

/** Whether the caller can write scripts somewhere, so the page offers "New script". */
export function useCanWriteScripts(): boolean {
  const { can, session } = useAuth();
  return session?.isSuperAdmin === true || can("script.manage");
}

/** A filter's value from the URL, or "" when the URL holds something the filter does not offer. */
function oneOf<T extends string>(value: string, allowed: readonly T[]): T | "" {
  return (allowed as readonly string[]).includes(value) ? (value as T) : "";
}

export function ScriptsPage() {
  const url = useUrlState();
  const navigate = useNavigate();
  const prefetch = usePrefetch();
  const tableRef = useRef<HTMLDivElement>(null);
  const canWrite = useCanWriteScripts();
  const categories = useScriptCategories();
  const search = url.get("q");
  const library = url.get("library");
  const organizationId = library && library !== "shared" ? library : "";
  const siteId = organizationId ? url.get("siteId") : "";
  const groupId = organizationId ? url.get("groupId") : "";
  const deviceId = organizationId ? url.get("deviceId") : "";
  // The filters live in the URL, so a filtered library can be linked and survives a reload.
  const source: ScriptSource | "" = oneOf(url.get("source"), SCRIPT_SOURCES);
  const category = url.get("category");
  const platform: ScriptPlatform | "" = oneOf(url.get("platform"), SCRIPT_PLATFORMS);
  const favoritesOnly = url.get("favorite") === "true";
  const filtered = Boolean(search || library || source || category || platform || favoritesOnly);

  const params = {
    q: search || undefined,
    level: library === "shared" ? "shared" : undefined,
    organizationId: organizationId || undefined,
    siteId: siteId || undefined,
    groupId: groupId || undefined,
    source: source || undefined,
    category: category || undefined,
    favorite: favoritesOnly ? "true" : undefined,
  };
  const list = useList<Script>(deviceId ? null : "/scripts", params, { keepPrevious: true });
  // The platform follows from each script's shell, so the list the server sent is narrowed here.
  const scripts = platform ? list.items.filter((s) => scriptOnPlatform(s, platform)) : list.items;
  const newLink = (
    <Link to="/scripts/new" state={FROM_PARENT} className={buttonClasses("primary")}>
      <Plus className="size-4" aria-hidden />
      New script
    </Link>
  );

  useRowKeys(tableRef, (link) => link.dataset.id && prefetch(`/scripts/${link.dataset.id}`));

  // A chosen device has its own view: what can be run on it, and what has run there.
  if (deviceId) {
    return (
      <>
        <PageHeader title="Scripts" subtitle="Run a script on this device, and read what has run on it." actions={canWrite ? newLink : undefined} />
        <Toolbar>
          <DeviceScope deviceId={deviceId} clearLabel="Show the scripts of every device" onClear={() => url.set({ deviceId: null })} />
        </Toolbar>
        <DeviceScripts key={deviceId} deviceId={deviceId} />
      </>
    );
  }

  return (
    <>
      <PageHeader
        title="Scripts"
        subtitle="The script library: the scripts that come with EasyRMM and your own. Shared scripts run in every organization; organization and site scripts run only there."
        actions={canWrite ? newLink : undefined}
      />
      <Toolbar>
        <SearchInput value={search} onChange={(v) => url.set({ q: v })} placeholder="Name or description" className="max-w-xs" />
        <LibrarySelect value={library} onChange={(v) => url.set({ library: v, siteId: null, groupId: null, deviceId: null })} />
        <FilterSelect
          label="Source"
          value={source}
          onChange={(v) => url.set({ source: v })}
          options={SCRIPT_SOURCES.map((s): FilterOption => [s, SOURCE_NAMES[s]])}
          className="min-w-28"
        />
        <FilterSelect
          label="Category"
          value={category}
          onChange={(v) => url.set({ category: v })}
          // A category from a link stays selectable while the list loads, and if this version no longer has it.
          options={[...new Set([...categories.items, ...(category ? [category] : [])])].map((c): FilterOption => [c, c])}
          className="min-w-44"
        />
        <FilterSelect
          label="Platform"
          value={platform}
          onChange={(v) => url.set({ platform: v })}
          options={SCRIPT_PLATFORMS.map((p): FilterOption => [p, PLATFORM_NAMES[p] ?? p])}
          className="min-w-28"
        />
        <label className="flex items-center gap-2 self-end pb-2 text-sm">
          <input type="checkbox" className="size-4 accent-accent" checked={favoritesOnly} onChange={(e) => url.set({ favorite: e.target.checked ? "true" : "" })} />
          Favourites only
        </label>
        {organizationId && <SiteSelect organizationId={organizationId} value={siteId} onChange={(v) => url.set({ siteId: v, groupId: null, deviceId: null })} />}
        {organizationId && <GroupSelect siteId={siteId} value={groupId} onChange={(v) => url.set({ groupId: v, deviceId: null })} />}
        {organizationId && <DeviceSelect organizationId={organizationId} siteId={siteId} groupId={groupId} value="" onChange={(v) => url.set({ deviceId: v })} />}
      </Toolbar>

      {list.isPending ? (
        <Spinner />
      ) : list.isError ? (
        <ErrorState error={list.error} onRetry={() => void list.refetch()} />
      ) : scripts.length === 0 ? (
        <EmptyState
          title={filtered ? "No scripts match these filters" : "No scripts yet"}
          icon={<FileCode2 className="size-8" aria-hidden />}
          action={!filtered && canWrite ? newLink : undefined}
        >
          {!filtered &&
            (canWrite
              ? "Add a PowerShell or cmd script for Windows devices, or a Bash, sh or Python 3 script for Linux devices, then run it on devices that have the EasyRMM agent."
              : "An administrator adds scripts to the library; you can run them on the devices you support once they do.")}
        </EmptyState>
      ) : (
        <>
          <TableWrap>
            <div ref={tableRef}>
              <table className="table-base">
                <thead>
                  <tr>
                    <th className="w-10">
                      <span className="sr-only">Favourite</span>
                    </th>
                    <th>Name</th>
                    <th className="hidden lg:table-cell">Category</th>
                    <th className="hidden md:table-cell">Runs in</th>
                    <th className="hidden sm:table-cell">Shell</th>
                    {/* With the category beside it, the table fits a 1440-pixel window without the timeout, which each script's page has. */}
                    <th className="hidden 2xl:table-cell">Timeout</th>
                    <th className="hidden min-[1440px]:table-cell">Updated</th>
                  </tr>
                </thead>
                <tbody>
                  {scripts.map((s) => {
                    const summary = descriptionSummary(s.description);
                    return (
                      <tr key={s.id} className="cursor-pointer" onClick={() => navigate(`/scripts/${s.id}`)} onMouseEnter={() => prefetch(`/scripts/${s.id}`)}>
                        <td>
                          <FavoriteStar script={s} />
                        </td>
                        <td>
                          <Link
                            to={`/scripts/${s.id}`}
                            className="rounded-sm font-medium hover:text-accent"
                            data-row-link
                            data-id={s.id}
                            onClick={(e) => e.stopPropagation()}
                            onFocus={() => prefetch(`/scripts/${s.id}`)}
                          >
                            {s.name}
                          </Link>
                          {s.builtin && <BuiltinBadge className="ml-2" />}
                          {summary && <p className="max-w-64 truncate text-xs text-muted sm:max-w-sm">{summary}</p>}
                          <p className="max-w-52 truncate text-xs text-muted md:hidden">{scriptScope(s)}</p>
                          {s.category && <p className="max-w-52 truncate text-xs text-muted lg:hidden">{s.category}</p>}
                        </td>
                        <td className="hidden whitespace-nowrap lg:table-cell">{s.category || <span className="text-muted">—</span>}</td>
                        <td className="hidden max-w-72 truncate md:table-cell">
                          {s.level === "shared" ? <span className="text-muted">All organizations</span> : scriptScope(s)}
                        </td>
                        <td className="hidden whitespace-nowrap sm:table-cell">{SHELL_NAMES[s.shell] ?? s.shell}</td>
                        <td className="hidden whitespace-nowrap text-muted 2xl:table-cell">{formatSeconds(s.timeoutSeconds)}</td>
                        <td className="hidden whitespace-nowrap text-muted min-[1440px]:table-cell" title={formatDateTime(s.updatedAt)}>
                          {formatRelative(s.updatedAt)}
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </TableWrap>
          <p className="mt-2 text-xs text-muted">
            {plural(scripts.length, "script")}
            <span className="hidden sm:inline">
              . Press <kbd>j</kbd> and <kbd>k</kbd> to move between rows, <kbd>/</kbd> to search.
            </span>
          </p>
        </>
      )}
    </>
  );
}

/** All scripts, the shared library, or one organization's scripts (with its sites'). */
function LibrarySelect({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const orgs = useOrganizations();
  const id = useId();
  return (
    <Field label="Library" htmlFor={id} className="min-w-44">
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)} disabled={orgs.isPending}>
        <option value="">All scripts</option>
        <option value="shared">Shared library</option>
        {orgs.items.map((o) => (
          <option key={o.id} value={o.id}>
            {o.name}
          </option>
        ))}
      </Select>
    </Field>
  );
}

/** A filter's option: its value in the URL, and its name. */
type FilterOption = [value: string, name: string];

/** A filter with "All" and its options. */
function FilterSelect({ label, value, onChange, options, className }: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  options: FilterOption[];
  className?: string;
}) {
  const id = useId();
  return (
    <Field label={label} htmlFor={id} className={className}>
      <Select id={id} value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">All</option>
        {options.map(([v, name]) => (
          <option key={v} value={v}>
            {name}
          </option>
        ))}
      </Select>
    </Field>
  );
}
