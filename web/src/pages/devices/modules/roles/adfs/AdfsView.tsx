import type { Device } from "../../../../../api/types";
import { Alert, Badge, Card, EmptyState, InlineError, KeyValueList, TableWrap } from "../../../../../components/ui";
import { formatDate, formatDateTime } from "../../../../../lib/format";
import { ModuleTab } from "../../ModuleTab";
import { SkeletonKeyValue, SkeletonTable } from "../../skeletons";
import { failureText, useWinmodRead, type WinmodOutcome } from "../../winmod";
import { attention, behaviorText, byExpiry, expiry, trustHealth, usedFor } from "./adfsText";
import type { AdfsEvents, AdfsStatus, AdfsTrusts } from "./types";

const STATE_TONE = { running: "ok", stopped: "danger", absent: "neutral" } as const;
const LEVEL_TONE = { critical: "danger", error: "danger", warning: "warn" } as const;

/** The AD FS module (ADR-0137): the farm, its certificates, its trusts and the recent errors. Read only. */
export function AdfsView({ device }: { device: Device }) {
  const status = useWinmodRead<AdfsStatus>(device.id, "adfs.status", {});
  const trusts = useWinmodRead<AdfsTrusts>(device.id, "adfs.trusts", {});
  const events = useWinmodRead<AdfsEvents>(device.id, "adfs.events", {});

  const st = status.data?.data ?? null;
  const failure = status.data?.failure;
  const lost = status.data?.lost;
  const refreshing = [status, trusts, events].some((r) => r.isFetching);

  return (
    <ModuleTab
      name="AD FS"
      asOf={st ? (status.data?.finishedAt ?? null) : null}
      refreshing={refreshing}
      loading={!st && !failure && !lost && !status.error}
      skeleton={
        <>
          <SkeletonKeyValue title="Federation service" rows={5} />
          <SkeletonTable title="Certificates" columns={4} rows={4} />
        </>
      }
      offline={status.data?.offline}
      unavailable={failure ? failureText(failure) : (lost ?? undefined)}
    >
      <InlineError error={status.error ?? trusts.error ?? events.error} />
      {st && <Service st={st} />}
      {st && <Certificates st={st} />}
      <Trusts outcome={trusts.data} />
      <Events outcome={events.data} />
    </ModuleTab>
  );
}

function Service({ st }: { st: AdfsStatus }) {
  const certs = attention(st.certificates);
  const items: [string, React.ReactNode][] = [
    ["Service", <Badge key="s" tone={STATE_TONE[st.serviceState as keyof typeof STATE_TONE] ?? "warn"}>{st.serviceState}</Badge>],
    ["Runs as", st.account ? `${st.account}${st.accountKind === "gmsa" ? " (managed service account)" : ""}` : "—"],
    ["Name", st.serviceName || "—"],
  ];
  if (st.farmRole) items.push(["This server", st.farmRole === "secondary" ? `Secondary${st.primaryServer ? `, primary is ${st.primaryServer}` : ""}` : "Primary"]);
  if (st.database) items.push(["Database", st.database === "wid" ? "Windows Internal Database" : `SQL Server on ${st.sqlServer}`]);
  if (st.behaviorLevel !== null) items.push(["Farm level", behaviorText(st.behaviorLevel)]);
  if (st.nodes.length > 0) items.push(["Farm servers", st.nodes.map((n) => `${n.name}${n.primary ? " (primary)" : ""}`).join(", ")]);
  if (st.autoRollover !== null) {
    items.push([
      "Automatic rollover",
      st.autoRollover
        ? `On: a new token certificate ${st.generationDays} days before the old one expires, in use ${st.promotionDays} days later`
        : "Off: token certificates must be replaced by hand",
    ]);
  }
  return (
    <Card title="Federation service">
      {st.serviceState !== "running" && <Alert tone="danger" className="mb-3" title="The AD FS service is not running">Sign-ins through this server fail.</Alert>}
      {certs.expired > 0 && (
        <Alert tone="danger" className="mb-3" title={certs.expired === 1 ? "A certificate has expired" : `${certs.expired} certificates have expired`} />
      )}
      {certs.soon > 0 && (
        <Alert tone="warn" className="mb-3" title={certs.soon === 1 ? "A certificate expires within 30 days" : `${certs.soon} certificates expire within 30 days`} />
      )}
      <KeyValueList items={items} />
      {st.notes.map((n) => (
        <p key={n} className="mt-3 text-xs text-muted">{n}</p>
      ))}
    </Card>
  );
}

function Certificates({ st }: { st: AdfsStatus }) {
  return (
    <Card title="Certificates" padded={false}>
      {st.certificates.length === 0 ? (
        <EmptyState compact title="No certificates">None could be read on this server.</EmptyState>
      ) : (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Used for</th>
                <th scope="col" className="hidden md:table-cell">Subject</th>
                <th scope="col">Expires</th>
                <th scope="col" className="hidden sm:table-cell">Automatic rollover</th>
              </tr>
            </thead>
            <tbody>
              {byExpiry(st.certificates).map((c) => {
                const left = expiry(c.expires);
                return (
                  <tr key={`${c.use}:${c.thumbprint}`}>
                    <td className="font-medium">{usedFor(c)}</td>
                    <td className="hidden md:table-cell">
                      {c.subject || "Not found"}
                      <div className="font-mono text-xs break-all text-muted">{c.thumbprint}</div>
                    </td>
                    <td className="whitespace-nowrap">
                      {formatDate(c.expires)} <Badge tone={left.tone} className="ml-1">{left.text}</Badge>
                    </td>
                    <td className="hidden sm:table-cell">
                      {c.newCertificateOn && <div>New certificate {formatDate(c.newCertificateOn)}</div>}
                      {c.switchOn ? <div>In use from {formatDate(c.switchOn)}</div> : "—"}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
    </Card>
  );
}

/** Why a card has nothing to show: still reading, or the read's own refusal. */
function Waiting({ outcome }: { outcome: WinmodOutcome<unknown> | undefined }) {
  const why = outcome?.failure ? failureText(outcome.failure) : outcome?.lost;
  return <p className="p-4 text-sm text-muted">{why ?? "Reading…"}</p>;
}

function Trusts({ outcome }: { outcome: WinmodOutcome<AdfsTrusts> | undefined }) {
  const t = outcome?.data;
  return (
    <>
      <Card title="Relying party trusts" padded={false}>
        {!t ? (
          <Waiting outcome={outcome} />
        ) : t.relyingParties.length === 0 ? (
          <EmptyState compact title="No relying party trusts">No application signs in through this server.</EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th scope="col">Name</th>
                  <th scope="col">Health</th>
                  <th scope="col" className="hidden sm:table-cell">Partner metadata</th>
                  <th scope="col" className="hidden md:table-cell">Their certificates expire</th>
                </tr>
              </thead>
              <tbody>
                {t.relyingParties.map((r) => {
                  const health = trustHealth(r);
                  return (
                    <tr key={r.name}>
                      <td>
                        <div className="font-medium">{r.name}</div>
                        <div className="text-xs break-all text-muted">{r.identifiers.join(", ")}</div>
                      </td>
                      <td><Badge tone={health.tone}>{health.text}</Badge></td>
                      <td className="hidden sm:table-cell">
                        {r.monitoring ? (r.autoUpdate ? "Monitored, updated automatically" : "Monitored") : "Not monitored"}
                        {r.lastChecked && <div className="text-xs text-muted">Checked {formatDateTime(r.lastChecked)}</div>}
                        {r.metadataUrl && <div className="text-xs break-all text-muted">{r.metadataUrl}</div>}
                      </td>
                      <td className="hidden md:table-cell">
                        {r.encryptionExpires && <div>Encryption {formatDate(r.encryptionExpires)}</div>}
                        {r.signingExpires && <div>Signing {formatDate(r.signingExpires)}</div>}
                        {!r.encryptionExpires && !r.signingExpires && "—"}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </TableWrap>
        )}
        {t?.truncated && <p className="px-4 py-2 text-xs text-muted">Only the first 200 trusts are shown.</p>}
      </Card>
      {t && (
        <Card title="Claims provider trusts">
          <ul className="flex flex-col gap-1 text-sm">
            {t.claimsProviders.map((c) => (
              <li key={c.name} className="flex items-center gap-2">
                {c.name}
                <Badge tone={c.enabled ? "ok" : "neutral"}>{c.enabled ? "Enabled" : "Disabled"}</Badge>
              </li>
            ))}
          </ul>
        </Card>
      )}
    </>
  );
}

function Events({ outcome }: { outcome: WinmodOutcome<AdfsEvents> | undefined }) {
  const list = outcome?.data?.events;
  return (
    <Card title="Recent warnings and errors" padded={false}>
      {!list ? (
        <Waiting outcome={outcome} />
      ) : list.length === 0 ? (
        <EmptyState compact title="Nothing recorded">The AD FS log holds no warning or error.</EmptyState>
      ) : (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">Time</th>
                <th scope="col">Level</th>
                <th scope="col" className="hidden sm:table-cell">Event</th>
                <th scope="col">Message</th>
              </tr>
            </thead>
            <tbody>
              {list.map((e, i) => (
                <tr key={i}>
                  <td className="whitespace-nowrap">{formatDateTime(e.time)}</td>
                  <td><Badge tone={LEVEL_TONE[e.level]}>{e.level}</Badge></td>
                  <td className="hidden sm:table-cell">{e.id}</td>
                  <td className="break-words whitespace-pre-line">{e.message}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
    </Card>
  );
}
