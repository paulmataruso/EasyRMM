import type { ReactNode } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Card, EmptyState, InlineError, KeyValueList, TableWrap } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { ModuleTab } from "../../ModuleTab";
import { SkeletonKeyValue, SkeletonTable } from "../../skeletons";
import { failureText, useWinmodRead } from "../../winmod";
import type { NpsClientList, NpsDecision, NpsEvents, NpsPolicies, NpsRequestPolicy, NpsStatus } from "./types";

const STATE_TONE = { running: "ok", stopped: "danger" } as const;

const yesNo = (v: boolean | null, yes: string, no: string) => (v === null ? "Unknown" : v ? yes : no);

function processingText(p: NpsRequestPolicy) {
  switch (p.processing) {
    case "windows":
      return "Checked on this server";
    case "forward":
      return `Sent to ${p.serverGroup || "a remote group"}`;
    case "accept":
      return "Accepted without checking";
    default:
      return "—";
  }
}

/** Which decisions Windows records, when it does not record both. */
function auditWarning(success: boolean | null, failure: boolean | null): string | null {
  if (success === false && failure === false) return "Auditing for Network Policy Server is off, so no decisions are recorded.";
  if (success === false) return "Auditing records denied access only; granted access is not listed.";
  if (failure === false) return "Auditing records granted access only; denied access is not listed.";
  return null;
}

/** The Network Policy Server module (ADR-0138): read only. */
export function NpsView({ device }: { device: Device }) {
  const status = useWinmodRead<NpsStatus>(device.id, "nps.status", {});
  const clients = useWinmodRead<NpsClientList>(device.id, "nps.clients", {});
  const policies = useWinmodRead<NpsPolicies>(device.id, "nps.policies", {});
  const events = useWinmodRead<NpsEvents>(device.id, "nps.events", {});

  const reads = [status, clients, policies, events];
  const failure = reads.map((r) => r.data?.failure).find(Boolean);
  const lost = reads.map((r) => r.data?.lost).find(Boolean);
  const st = status.data?.data ?? null;
  const clientList = clients.data?.data ?? null;
  const pol = policies.data?.data ?? null;
  const ev = events.data?.data ?? null;
  const audit = ev ? auditWarning(ev.auditSuccess, ev.auditFailure) : st ? auditWarning(st.auditSuccess, st.auditFailure) : null;

  return (
    <ModuleTab
      name="Network Policy Server"
      asOf={st ? (status.data?.finishedAt ?? null) : null}
      refreshing={reads.some((r) => r.isFetching)}
      loading={!st && !failure && !lost && !status.error}
      skeleton={
        <>
          <SkeletonKeyValue title="Server" rows={4} />
          <SkeletonTable title="Network policies" columns={4} rows={3} />
        </>
      }
      offline={status.data?.offline}
      unavailable={failure ? failureText(failure) : (lost ?? undefined)}
    >
      <InlineError error={status.error ?? clients.error ?? policies.error ?? events.error} />
      {st && (
        <Card title="Server">
          <KeyValueList
            items={[
              ["Service", <Badge key="s" tone={STATE_TONE[st.serviceState as keyof typeof STATE_TONE] ?? "warn"}>{st.serviceState}</Badge>],
              ["Registered in Active Directory", st.domainJoined ? yesNo(st.registered, "Yes", "No") : "Not in a domain"],
              ["Log files", st.fileLogging ? `${st.logFolder}${st.logNewFile === "never" ? "" : ` (new file ${st.logNewFile})`}` : "Off"],
              ["If logging fails", st.discardOnLogFailure ? "Requests are refused" : "Requests are still answered"],
              ["SQL Server logging", yesNo(st.sqlLogging, "On", "Off")],
            ]}
          />
          {st.domainJoined && st.registered === false && (
            <Alert tone="warn" className="mt-3" title="Not registered in Active Directory">
              The server may be unable to read users' dial-in settings.
            </Alert>
          )}
        </Card>
      )}
      {clientList && (
        <Card title="RADIUS clients" padded={false}>
          {clientList.clients.length === 0 ? (
            <EmptyState compact title="No RADIUS clients">No switch, access point or VPN server may ask this server yet.</EmptyState>
          ) : (
            <Table head={["Name", "Address", "Vendor", "State"]}>
              {clientList.clients.map((c) => (
                <tr key={c.name}>
                  <td className="font-medium">{c.name}</td>
                  <td className="break-all">{c.address}</td>
                  <td>{c.vendor || "—"}</td>
                  <td>{c.enabled ? <Badge tone="ok">enabled</Badge> : <Badge>disabled</Badge>}</td>
                </tr>
              ))}
            </Table>
          )}
          {clientList.truncated && <Note>Only the first 300 clients are shown.</Note>}
        </Card>
      )}
      {pol && (
        <>
          <Card title="Connection request policies" padded={false}>
            {pol.requestPolicies.length === 0 ? (
              <EmptyState compact title="No connection request policies">Every request is refused.</EmptyState>
            ) : (
              <Table head={["Order", "Name", "Requests are", "Conditions"]}>
                {pol.requestPolicies.map((p, i) => (
                  <tr key={p.name}>
                    <td>{i + 1}</td>
                    <td className="font-medium">{p.name}{!p.enabled && <Badge className="ml-2">disabled</Badge>}</td>
                    <td>{processingText(p)}</td>
                    <td><Conditions list={p.conditions} /></td>
                  </tr>
                ))}
              </Table>
            )}
          </Card>
          <Card title="Network policies" padded={false}>
            {pol.networkPolicies.length === 0 ? (
              <EmptyState compact title="No network policies">Every request checked here is refused.</EmptyState>
            ) : (
              <Table head={["Order", "Name", "Access", "Conditions"]}>
                {pol.networkPolicies.map((p, i) => (
                  <tr key={p.name}>
                    <td>{i + 1}</td>
                    <td className="font-medium">{p.name}{!p.enabled && <Badge className="ml-2">disabled</Badge>}</td>
                    <td>{p.access === "" ? "—" : <Badge tone={p.access === "grant" ? "ok" : "danger"}>{p.access}</Badge>}</td>
                    <td><Conditions list={p.conditions} /></td>
                  </tr>
                ))}
              </Table>
            )}
            <Note>Tried from the top; the first enabled policy whose conditions match decides.{pol.truncated ? " The list was too long to show in full." : ""}</Note>
          </Card>
          {pol.serverGroups.length > 0 && (
            <Card title="Remote RADIUS server groups" padded={false}>
              <Table head={["Group", "Servers"]}>
                {pol.serverGroups.map((g) => (
                  <tr key={g.name}>
                    <td className="font-medium">{g.name}</td>
                    <td>
                      {g.servers.map((s) => (
                        <div key={s.address} className="break-all">
                          {s.address} (ports {s.authPort} and {s.accountingPort}, priority {s.priority}, weight {s.weight})
                        </div>
                      ))}
                    </td>
                  </tr>
                ))}
              </Table>
            </Card>
          )}
        </>
      )}
      {audit && <Alert tone="warn" title="Decisions are not all recorded">{audit}</Alert>}
      {ev && (
        <Card title="Recent decisions" padded={false}>
          {ev.events.length === 0 ? (
            <EmptyState compact title="No decisions">The Security log holds no access decisions from this server.</EmptyState>
          ) : (
            <Table head={["When", "Result", "User", "From", "Policy", "Reason"]}>
              {ev.events.map((d, i) => (
                <DecisionRow key={`${d.time}-${i}`} d={d} />
              ))}
            </Table>
          )}
        </Card>
      )}
    </ModuleTab>
  );
}

function DecisionRow({ d }: { d: NpsDecision }) {
  return (
    <tr className={d.granted ? undefined : "bg-danger-soft/40"}>
      <td className="whitespace-nowrap">{formatDateTime(d.time)}</td>
      <td>{d.granted ? <Badge tone="ok">granted</Badge> : <Badge tone="danger">denied</Badge>}</td>
      <td className="break-all font-medium">{d.user || "—"}</td>
      <td>{d.client || d.clientAddress || "—"}{d.portType && <span className="block text-xs text-muted">{d.portType}</span>}</td>
      <td>{d.policy || d.requestPolicy || "—"}</td>
      <td>{d.granted ? "—" : <>{d.reason || "—"}{d.reasonCode !== null && <span className="ml-1 text-xs text-muted">(code {d.reasonCode})</span>}</>}</td>
    </tr>
  );
}

function Conditions({ list }: { list: string[] }) {
  if (list.length === 0) return <>—</>;
  return (
    <ul>
      {list.map((c, i) => (
        <li key={i} className="break-all">{c}</li>
      ))}
    </ul>
  );
}

function Table({ head, children }: { head: string[]; children: ReactNode }) {
  return (
    <TableWrap className="rounded-none border-0">
      <table className="table-base">
        <thead>
          <tr>{head.map((h) => <th key={h} scope="col">{h}</th>)}</tr>
        </thead>
        <tbody>{children}</tbody>
      </table>
    </TableWrap>
  );
}

function Note({ children }: { children: ReactNode }) {
  return <p className="border-t border-line px-4 py-2 text-xs text-muted">{children}</p>;
}
