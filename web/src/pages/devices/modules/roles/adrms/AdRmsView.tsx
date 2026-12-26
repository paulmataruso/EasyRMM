import type { Device } from "../../../../../api/types";
import { Alert, Badge, Card, EmptyState, InlineError, KeyValueList, TableWrap } from "../../../../../components/ui";
import { formatDate, formatDateTime } from "../../../../../lib/format";
import { ModuleTab } from "../../ModuleTab";
import { SkeletonKeyValue, SkeletonTable } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import { CERT_WARN_DAYS, daysUntil, problems } from "./health";
import type { AdRmsStatus } from "./types";

const DATABASE = { wid: "Windows Internal Database", sql: "SQL Server", "": "Unknown" } as const;

/** The AD RMS module (ADR-0140): whether the server is healthy and when its certificate ends. It changes nothing. */
export function AdRmsView({ device }: { device: Device }) {
  const status = useWinmodRead<AdRmsStatus>(device.id, "ad_rms.status", {});
  const st = status.data?.data ?? null;
  const failure = status.data?.failure;
  const lost = status.data?.lost;

  return (
    <ModuleTab
      name="AD RMS"
      asOf={st ? (status.data?.finishedAt ?? null) : null}
      refreshing={status.isFetching}
      loading={!st && !failure && !lost && !status.error}
      skeleton={
        <>
          <SkeletonKeyValue title="Cluster" rows={4} />
          <SkeletonTable title="Recent problems in the log" columns={3} rows={3} />
        </>
      }
      offline={status.data?.offline}
      unavailable={failure ? failureText(failure) : (lost ?? undefined)}
    >
      <InlineError error={status.error} />
      {st && (st.configured ? <Cluster st={st} now={new Date()} /> : <NotConfigured />)}
    </ModuleTab>
  );
}

function NotConfigured() {
  return (
    <Card title="Status">
      <p className="flex flex-wrap items-center gap-2">
        <Badge>Not configured</Badge>
        <span>The AD RMS role is installed on this computer, but no cluster has been set up on it.</span>
      </p>
    </Card>
  );
}

function Cluster({ st, now }: { st: AdRmsStatus; now: Date }) {
  const wrong = problems(st, now);
  const end = st.certificate.expiresAt;
  const days = end ? daysUntil(end, now) : null;
  const urls = [
    ["Licensing (intranet)", st.intranetLicensingUrl],
    ["Certification (intranet)", st.intranetCertificationUrl],
    ["Licensing (extranet)", st.extranetLicensingUrl],
    ["Certification (extranet)", st.extranetCertificationUrl],
  ] as const;
  const events = st.events ?? [];

  return (
    <>
      <Card title="Status">
        {wrong.length === 0 ? (
          <Badge tone="ok">Healthy</Badge>
        ) : (
          <>
            <Badge tone="danger">Problems</Badge>
            <ul className="mt-2 list-disc pl-5">
              {wrong.map((w) => (
                <li key={w}>{w}</li>
              ))}
            </ul>
          </>
        )}
        {(st.notes ?? []).map((n) => (
          <p key={n} className="mt-2 text-sm text-muted">{n}</p>
        ))}
      </Card>
      <Card title="Server licensor certificate">
        <KeyValueList
          items={[
            ["Name", st.certificate.name || "—"],
            ["Ends", end ? formatDate(end) : "Could not be read"],
          ]}
        />
        {days !== null && days >= 0 && days < CERT_WARN_DAYS && (
          <Alert tone="warn" className="mt-3" title={`The certificate ends in ${days} ${days === 1 ? "day" : "days"}`}>
            Renew it before then, or people can no longer protect or open documents.
          </Alert>
        )}
      </Card>
      <Card title="Cluster">
        <KeyValueList
          items={[
            ...urls.map(([label, url]): [string, string] => [label, url || "Not set"]),
            ["Registered in Active Directory", st.scpRegistered === null ? "Unknown" : st.scpRegistered ? "Yes" : "No"],
            ["Servers", st.servers?.length ? st.servers.join(", ") : "Unknown"],
            ["Database", st.database.server ? `${DATABASE[st.database.kind]} (${st.database.server})` : DATABASE[st.database.kind]],
            ["Application pool", `${st.appPool.name}: ${st.appPool.state || "missing"}`],
          ]}
        />
      </Card>
      <Card title="Services" padded={false}>
        {!st.services?.length ? (
          <EmptyState compact title="No services">No AD RMS service was found.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Service</th>
                  <th scope="col">State</th>
                  <th scope="col">Starts</th>
                </tr>
              </thead>
              <tbody>
                {st.services.map((s) => (
                  <tr key={s.name}>
                    <td>{s.displayName}</td>
                    <td>{s.state}</td>
                    <td>{s.startType}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
      <Card title="Recent problems in the log" padded={false}>
        {events.length === 0 ? (
          <EmptyState compact title="Nothing to show">AD RMS has logged no warnings or errors.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">When</th>
                  <th scope="col">Event</th>
                  <th scope="col">Message</th>
                </tr>
              </thead>
              <tbody>
                {events.map((e, i) => (
                  <tr key={`${e.time}-${e.id}-${i}`}>
                    <td className="whitespace-nowrap">{formatDateTime(e.time)}</td>
                    <td>
                      <Badge tone={e.level === "error" ? "danger" : "warn"}>{e.level}</Badge> {e.id}
                    </td>
                    <td className="break-words">{e.message}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>
    </>
  );
}
