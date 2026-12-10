import { Link } from "react-router";
import { Radio, Search } from "lucide-react";
import { errorMessage } from "../../api/client";
import { Alert, Badge, Card, EmptyState, Spinner, TableWrap } from "../../components/ui";
import { collectedSourceName } from "../devices/collectedLogsText";
import { compact, useOverview } from "./LoggingOverview";
import { appLabel, useLogFilters } from "./logFilters";

/** A link to another view of the module with filters set, keeping the rest of the address. */
function useViewLink() {
  const { url } = useLogFilters();
  return (view: string, extra: Record<string, string>) => {
    const p = new URLSearchParams(url.params);
    p.set("view", view);
    for (const [k, v] of Object.entries(extra)) p.set(k, v);
    return `?${p.toString()}`;
  };
}

function Counts({ errors, warnings }: { errors: number; warnings: number }) {
  return (
    <>
      <td className="px-3 py-2 text-right tabular-nums">{errors ? <Badge tone="danger">{errors.toLocaleString()}</Badge> : <span className="text-subtle">0</span>}</td>
      <td className="px-3 py-2 text-right tabular-nums">{warnings ? <Badge tone="warn">{warnings.toLocaleString()}</Badge> : <span className="text-subtle">0</span>}</td>
    </>
  );
}

/**
 * Applications: what the collectors found installed on the computers (ADR-0060 amendment) and how much each
 * logged, with the errors and warnings in the range. Nothing was configured to get here: the agent looks for the
 * services in its catalog. A row opens the search or the live view for that application.
 */
export function LoggingApps() {
  const q = useOverview();
  const link = useViewLink();
  if (q.isError) return <Alert tone="danger">{errorMessage(q.error)}</Alert>;
  if (!q.data) return <Spinner label="Reading the applications" />;
  const apps = q.data.apps;
  return (
    <div className="flex flex-col gap-3">
      <p className="text-sm text-muted">
        The agent on each computer looks for the services it knows (nginx, Apache, BIND, DHCP servers, Docker, PostgreSQL, MySQL, Postfix, IIS, DNS, Active Directory and more) and reads their logs: errors and the few events that
        matter, not every line. Access logs and the output of Docker containers are off until an organization turns them on in its log settings.
      </p>
      {apps.length === 0 ? (
        <EmptyState title="No application logs in this range">
          No service the agent knows logged anything for this scope and range, or none is installed on these computers.
        </EmptyState>
      ) : (
        <Card padded={false}>
          <TableWrap>
            <table className="w-full text-sm">
              <thead>
                <tr className="border-b border-line text-left text-xs text-muted">
                  <th className="px-3 py-2 font-medium">Application</th>
                  <th className="px-3 py-2 font-medium">System</th>
                  <th className="px-3 py-2 text-right font-medium">Computers</th>
                  <th className="px-3 py-2 text-right font-medium">Events</th>
                  <th className="px-3 py-2 text-right font-medium">Errors</th>
                  <th className="px-3 py-2 text-right font-medium">Warnings</th>
                  <th className="px-3 py-2 font-medium">Logs</th>
                  <th className="px-3 py-2 font-medium">
                    <span className="sr-only">Open</span>
                  </th>
                </tr>
              </thead>
              <tbody className="divide-y divide-line">
                {apps.map((a) => (
                  <tr key={a.app}>
                    <th scope="row" className="px-3 py-2 text-left font-medium">
                      {appLabel(a.app)}
                    </th>
                    <td className="px-3 py-2">{a.os.map((o) => (o === "windows" ? "Windows" : "Linux")).join(", ") || "Any"}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{a.devices.toLocaleString()}</td>
                    <td className="px-3 py-2 text-right tabular-nums">{compact(a.events)}</td>
                    <Counts errors={a.errors} warnings={a.warnings} />
                    <td className="px-3 py-2 text-xs text-muted">{a.sources.map(collectedSourceName).join(", ")}</td>
                    <td className="px-3 py-2">
                      <span className="flex items-center justify-end gap-3">
                        <Link className="inline-flex items-center gap-1 text-accent hover:underline" to={link("search", { app: a.app })} aria-label={`Search ${appLabel(a.app)} logs`}>
                          <Search className="size-3.5" aria-hidden /> Search
                        </Link>
                        <Link className="inline-flex items-center gap-1 text-accent hover:underline" to={link("live", { app: a.app })} aria-label={`Watch ${appLabel(a.app)} logs live`}>
                          <Radio className="size-3.5" aria-hidden /> Live
                        </Link>
                      </span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        </Card>
      )}
    </div>
  );
}

/**
 * Computers: the ones that logged most in the range, with their errors and warnings, each opening that computer's
 * logs. A computer's own page has its logs too; this is the view across computers, for finding the noisy one.
 */
export function LoggingDevices() {
  const q = useOverview();
  const link = useViewLink();
  if (q.isError) return <Alert tone="danger">{errorMessage(q.error)}</Alert>;
  if (!q.data) return <Spinner label="Reading the computers" />;
  const devices = q.data.devices;
  if (devices.length === 0) return <EmptyState title="No computers logged in this range">Try a longer range or another scope.</EmptyState>;
  return (
    <Card title="The busiest computers" padded={false}>
      <TableWrap>
        <table className="w-full text-sm">
          <thead>
            <tr className="border-b border-line text-left text-xs text-muted">
              <th className="px-3 py-2 font-medium">Computer</th>
              <th className="px-3 py-2 text-right font-medium">Events</th>
              <th className="px-3 py-2 text-right font-medium">Errors</th>
              <th className="px-3 py-2 text-right font-medium">Warnings</th>
              <th className="px-3 py-2 font-medium">
                <span className="sr-only">Open</span>
              </th>
            </tr>
          </thead>
          <tbody className="divide-y divide-line">
            {devices.map((d) => (
              <tr key={d.deviceId}>
                <th scope="row" className="px-3 py-2 text-left font-medium">
                  {d.name ?? d.deviceId}
                </th>
                <td className="px-3 py-2 text-right tabular-nums">{compact(d.events)}</td>
                <Counts errors={d.errors} warnings={d.warnings} />
                <td className="px-3 py-2">
                  <span className="flex items-center justify-end gap-3">
                    <Link className="text-accent hover:underline" to={link("search", { deviceId: d.deviceId })} aria-label={`Search the logs of ${d.name ?? d.deviceId}`}>
                      Search
                    </Link>
                    <Link className="text-accent hover:underline" to={link("live", { deviceId: d.deviceId })} aria-label={`Watch the logs of ${d.name ?? d.deviceId} live`}>
                      Live
                    </Link>
                    <Link className="text-accent hover:underline" to={`/devices/${d.deviceId}`} aria-label={`Open ${d.name ?? d.deviceId}`}>
                      Open
                    </Link>
                  </span>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
    </Card>
  );
}
