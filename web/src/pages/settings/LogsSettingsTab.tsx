import { useState } from "react";
import { Link } from "react-router";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { LogSettings, LogSpace, LogUsage } from "../../api/types";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, buttonClasses, Card, EmptyState, ErrorState, SettingsGrid, SettingsWide, Spinner, TableWrap } from "../../components/ui";
import { formatNumber, formatSize } from "../../lib/format";
import { LogValuesForm } from "./LogValuesForm";

/**
 * Settings > Log settings (ADR-0060): the log store's disk, how long device logs are kept and the daily limits for the
 * platform, and what each organization uses of the store. An organization's own values are on its Logs tab (ADR-0143).
 * The switches that turn collecting and configuring on are agent settings, on the Agent settings page.
 */
export function LogsSettingsTab() {
  const platform = useApi<LogSettings>("/settings/logs");
  const usage = useApi<{ items: LogUsage[] }>("/logs/usage");
  if (platform.isPending) return <Spinner />;
  if (platform.isError) return <ErrorState error={platform.error} onRetry={() => void platform.refetch()} />;
  return (
    <SettingsGrid>
      {platform.data.storeReady === false && (
        <SettingsWide>
          <Alert tone="warn" title="The log store is not available">
            Nothing is stored or forwarded until it is. The settings below are kept and apply when it is.
          </Alert>
        </SettingsWide>
      )}
      <DiskCard />
      <Card title="Platform">
        <p className="mb-3 text-sm text-muted">What every organization gets unless it has a value of its own on its Logs tab.</p>
        <LogValuesForm path="/settings/logs" settings={platform.data} inherits={false} />
      </Card>
      <SettingsWide>
      <Card title="Organizations" padded={false}>
        <p className="border-b border-line px-4 py-3 text-sm text-muted">
          An organization&apos;s own retention, mode, daily limits and share of the disk are set on the Logs tab of its page. This is
          what each one keeps and uses.
        </p>
        {usage.isPending ? (
          <Spinner />
        ) : usage.isError ? (
          <div className="p-4">
            <EmptyState compact title="Usage is not available">
              The log store cannot be reached, so what each organization uses is not shown.
            </EmptyState>
          </div>
        ) : (
          <OrganizationsTable items={usage.data.items} />
        )}
      </Card>
      </SettingsWide>
    </SettingsGrid>
  );
}

/** The log store's disk: its size and free space, the floor, the cap, whether ingest is stopped, and the ballast. */
function DiskCard() {
  const space = useApi<LogSpace>("/logs/space");
  if (space.isPending) return null;
  if (space.isError) return null;
  const s = space.data;
  return (
    <Card title="Disk">
      {s.stopped && (
        <Alert tone="danger" title="The log store is not taking logs">
          {s.reason}. Computers keep their logs and send them when there is room again.
        </Alert>
      )}
      {!s.stopped && s.sharePastStart && (
        <Alert tone="warn" title="The store is nearly full">
          Organizations that hold more than their share are refused first, so that one cannot stop the others.
        </Alert>
      )}
      {s.ballast === "missing" && (
        <Alert tone="warn" title="The ballast file is missing">
          It is 2 GiB kept in the logs directory so that PostgreSQL can be started again if the disk fills. Running setup.sh again writes it, when there is room.
        </Alert>
      )}
      <dl className="mt-3 grid grid-cols-2 gap-x-6 gap-y-2 text-sm sm:grid-cols-4">
        <div>
          <dt className="text-xs text-muted">Logs stored</dt>
          <dd>{formatSize(s.storeBytes)}</dd>
        </div>
        {s.measured ? (
          <>
            <div>
              <dt className="text-xs text-muted">Free on the disk</dt>
              <dd>
                {formatSize(s.freeBytes)} of {formatSize(s.totalBytes)}
              </dd>
            </div>
            <div>
              <dt className="text-xs text-muted">Floor</dt>
              <dd>{formatSize(s.floorBytes)}</dd>
            </div>
          </>
        ) : (
          <div className="col-span-2">
            <dt className="text-xs text-muted">Free space</dt>
            <dd className="text-muted">Not measured: the server does not see the logs directory.</dd>
          </div>
        )}
        <div>
          <dt className="text-xs text-muted">Size cap</dt>
          <dd>{s.maxBytes > 0 ? formatSize(s.maxBytes) : "None"}</dd>
        </div>
      </dl>
    </Card>
  );
}

function OrganizationsTable({ items }: { items: LogUsage[] }) {
  return (
    <TableWrap className="rounded-none border-0">
      <table className="data-table">
        <thead>
          <tr>
            <th>Organization</th>
            <th>Kept for</th>
            <th>Mode</th>
            <th>Last 24 hours</th>
            <th>Stored</th>
            <th>
              <span className="sr-only">Actions</span>
            </th>
          </tr>
        </thead>
        <tbody>
          {items.map((u) => (u.orphaned ? <OrphanedRow key={u.organizationId} u={u} /> : <OrganizationRow key={u.organizationId} u={u} />))}
        </tbody>
      </table>
    </TableWrap>
  );
}

/**
 * Logs of an organization the main database does not know: nothing deletes them but their retention and this button,
 * so that a wrong or restored main database never deletes logs by itself (ADR-0060).
 */
function OrphanedRow({ u }: { u: LogUsage }) {
  const toast = useToast();
  const [asking, setAsking] = useState(false);
  const purge = useApiMutation(() => api.del<{ blocks: number; events: number }>(`/logs/orphaned/${u.organizationId}`), {
    invalidate: ["/logs/usage", "/audit"],
    onSuccess: (r) => {
      toast.success(`Deleted ${formatNumber(r.events)} events.`);
      setAsking(false);
    },
  });
  return (
    <tr>
      <td className="font-medium">
        {u.name}
        <span className="block text-xs text-warn">Orphaned: the organization is gone, its logs stay until their retention ends</span>
      </td>
      <td colSpan={2}>Kept by retention</td>
      <td>{formatSize(u.dayBytes)}</td>
      <td>{formatSize(u.totalBytes)}</td>
      <td className="text-right">
        <Button size="sm" onClick={() => setAsking(true)} aria-label={`Delete the orphaned logs of ${u.name}`}>
          Delete logs
        </Button>
        <ConfirmDialog
          open={asking}
          onClose={() => setAsking(false)}
          onConfirm={() => purge.mutate()}
          title="Delete orphaned logs?"
          confirmLabel="Delete"
          loading={purge.isPending}
          error={purge.error}
        >
          Every event the log store holds of this organization is deleted now. It cannot be undone, and it is recorded in the audit log.
        </ConfirmDialog>
      </td>
    </tr>
  );
}

function OrganizationRow({ u }: { u: LogUsage }) {
  const e = u.effective;
  return (
    <tr>
      <td className="font-medium">{u.name}</td>
      <td>{e.mode === "forward" ? "Not kept" : `${e.retentionDays} days`}</td>
      <td>{e.mode === "forward" ? "Forward only" : "Stored"}</td>
      <td>
        {formatSize(u.dayBytes)}
        {e.organizationDailyBytes > 0 && <span className="text-xs text-muted"> of {formatSize(e.organizationDailyBytes)}</span>}
      </td>
      <td>{formatSize(u.totalBytes)}</td>
      <td className="text-right">
        <Link className={buttonClasses("secondary", "sm")} to={`/organizations/${u.organizationId}?tab=logs`} aria-label={`Settings of ${u.name}`}>
          Settings
        </Link>
      </td>
    </tr>
  );
}
