import { useEffect } from "react";
import { Camera, HandHelping } from "lucide-react";
import { useApi, useList } from "../../api/hooks";
import { DeviceScope, OrganizationSelect, SearchInput, SiteSelect } from "../../components/Filters";
import { Button, EmptyState, ErrorState, PageHeader, Select, Spinner, TableWrap, Toolbar } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { HelpRequestDialog } from "./HelpRequestDialog";
import { StateBadge } from "./helpText";
import type { HelpRequest } from "./types";

/**
 * Get help (ADR-0121): the requests people sent from their computers, open ones first and the oldest of them on top.
 */
export function HelpRequestsPage() {
  const url = useUrlState();
  const state = url.get("state");
  const organizationId = url.get("organizationId");
  const siteId = url.get("siteId");
  const deviceId = url.get("deviceId");
  const mine = url.get("mine") === "true";
  const search = url.get("search");
  const q = useList<HelpRequest>(
    "/help-requests",
    {
      state: state || undefined,
      organizationId: organizationId || undefined,
      siteId: siteId || undefined,
      deviceId: deviceId || undefined,
      mine: mine ? "true" : undefined,
      search: search || undefined,
    },
    { refetchInterval: 15_000 },
  );
  const open = useApi<{ open: number }>("/help-requests/count", undefined, { refetchInterval: 15_000 }).data?.open ?? 0;

  // A technician leaves this page open in a tab: the tab says how many wait.
  useEffect(() => {
    const previous = document.title;
    document.title = `${open > 0 ? `(${open}) ` : ""}Help requests · EasyRMM`;
    return () => {
      document.title = previous;
    };
  }, [open]);

  return (
    <>
      <PageHeader title="Help requests" subtitle="What people asked from the Get help button on their computers." />
      <Toolbar>
        <Select aria-label="State" value={state} onChange={(e) => url.set({ state: e.target.value || null })}>
          <option value="">Open and in progress</option>
          <option value="open">Open</option>
          <option value="in_progress">In progress</option>
          <option value="closed">Closed</option>
          <option value="all">All</option>
        </Select>
        <OrganizationSelect value={organizationId} onChange={(v) => url.set({ organizationId: v || null, siteId: null })} />
        {organizationId && <SiteSelect organizationId={organizationId} value={siteId} onChange={(v) => url.set({ siteId: v || null })} />}
        <label className="flex items-center gap-1.5 text-sm">
          <input type="checkbox" checked={mine} onChange={(e) => url.set({ mine: e.target.checked ? "true" : null })} />
          Assigned to me
        </label>
        <SearchInput value={search} onChange={(v) => url.set({ search: v || null })} label="Search requests" placeholder="Search text, person or computer" />
        {deviceId && <DeviceScope deviceId={deviceId} onClear={() => url.set({ deviceId: null })} clearLabel="Show all computers" />}
      </Toolbar>

      {q.isPending ? (
        <Spinner />
      ) : q.isError ? (
        <ErrorState error={q.error} onRetry={() => void q.refetch()} />
      ) : q.items.length === 0 ? (
        <EmptyState title="No help requests here" icon={<HandHelping className="size-6" aria-hidden />}>
          Get help is turned on for each organization, under its Agent settings.
        </EmptyState>
      ) : (
        <TableWrap>
          <table>
            <thead>
              <tr>
                <th>State</th>
                <th>Request</th>
                <th>Computer and person</th>
                <th>Place</th>
                <th>Assigned to</th>
                <th>Sent</th>
              </tr>
            </thead>
            <tbody>
              {q.items.map((r) => (
                <tr key={r.id}>
                  <td>
                    <StateBadge state={r.state} />
                  </td>
                  <td className="max-w-md">
                    <Button variant="ghost" size="sm" className="max-w-full" onClick={() => url.set({ request: r.id })}>
                      <span className="font-medium">{r.reference}</span>
                      <span className="truncate">{r.text.split("\n")[0]}</span>
                      {r.screenshots > 0 && <Camera className="size-4 shrink-0" aria-label="Has a screenshot" />}
                    </Button>
                  </td>
                  <td>
                    {r.deviceName}
                    <span className="block text-muted">{r.user}</span>
                  </td>
                  <td>
                    {r.organizationName}
                    <span className="block text-muted">{r.siteName}</span>
                  </td>
                  <td>{r.assigneeName || <span className="text-muted">Nobody</span>}</td>
                  <td title={formatDateTime(r.createdAt)}>{formatRelative(r.createdAt)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      <HelpRequestDialog id={url.get("request")} onClose={() => url.set({ request: null })} />
    </>
  );
}
