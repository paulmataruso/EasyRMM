import type { Bmc, BmcEvent } from "../../api/bmcTypes";
import { Alert, Badge, Dot, KeyValueList, Mono, TableWrap, type Tone } from "../../components/ui";
import { formatDateTime, formatRelative } from "../../lib/format";
import { stateWords } from "../devices/diskHealthText";
import { hwReasonText } from "../devices/hardwareHealthText";

const KIND_LABELS: Record<string, string> = {
  sensor: "Temperature or fan",
  psu: "Power supply",
  bmc_controller: "Storage controller",
  bmc_volume: "Volume",
  bmc_drive: "Drive",
  bmc_memory: "Memory module",
  bmc_battery: "Battery",
};
const SEVERITY: Record<BmcEvent["severity"], { label: string; tone: Tone }> = {
  ok: { label: "OK", tone: "ok" },
  warning: { label: "Warning", tone: "warn" },
  critical: { label: "Critical", tone: "danger" },
  unknown: { label: "Unknown", tone: "neutral" },
};

/** Why a reading was not made, in a sentence. */
export function bmcReasonText(reason: string): string {
  switch (reason) {
    case "bad_checksum":
      return "the controller's certificate is not the one pinned";
    case "access_denied":
      return "the controller refused the account, or the account could not be opened";
    case "bad_answer":
      return "the controller answered in a shape that is not known";
    case "timeout":
      return "the controller did not answer in time";
    case "io_error":
      return "the controller could not be reached";
    default:
      return hwReasonText(reason) || reason;
  }
}

/** What a controller's state is, for a badge: "Read", or "Not read". */
export function BmcStateBadge({ bmc }: { bmc: Bmc }) {
  if (bmc.pinChanged) return <Badge tone="danger">Certificate changed</Badge>;
  if (bmc.state === "") return <Badge>Not read yet</Badge>;
  if (bmc.state === "read") {
    const h = bmc.health.toLowerCase();
    if (h === "critical") return <Badge tone="danger">Critical</Badge>;
    if (h === "warning") return <Badge tone="warn">Warning</Badge>;
    if (h === "ok") return <Badge tone="ok">OK</Badge>;
    return <Badge tone="neutral">Read</Badge>;
  }
  return <Badge tone="warn">Not read</Badge>;
}

/**
 * What the controller reported: its own facts, the judged temperatures, fans and power supplies, and the newest entries
 * of its event log. The console says "read through Redfish" only for readings that came from a controller.
 */
export function BmcReading({ bmc }: { bmc: Bmc }) {
  const read = bmc.state === "read";
  return (
    <div className="flex flex-col gap-3">
      {bmc.pinChanged && (
        <Alert tone="danger" title="The controller's certificate changed">
          The controller now presents <Mono>{bmc.seen}</Mono> and the pinned one is <Mono>{bmc.pin}</Mono>. Reading is stopped until you reset the pin, if
          the change is expected.
        </Alert>
      )}
      {bmc.state !== "" && !read && !bmc.pinChanged && (
        <Alert tone="warn" title="The last reading did not read the controller">
          {bmcReasonText(bmc.reason)}
          {bmc.detail ? `. ${bmc.detail}` : "."}
        </Alert>
      )}
      <KeyValueList
        narrow
        items={[
          ["Address", <Mono key="a">{bmc.address}</Mono>],
          ["Model", bmc.model || "Not reported"],
          ["Power", bmc.powerState || "Not reported"],
          ["Health", bmc.health || "Not reported"],
          ["Last reading", bmc.readAt ? `${formatRelative(bmc.readAt)} (${formatDateTime(bmc.readAt)}), read through Redfish` : "None yet"],
          ["Certificate pin", bmc.pin ? <Mono key="p" className="break-all">{bmc.pin}</Mono> : "Not pinned yet: the first reading pins it"],
        ]}
      />
      {read && bmc.items.length > 0 && (
        <TableWrap>
          <table className="table-base">
            <thead>
              <tr>
                <th scope="col">What</th>
                <th scope="col">Kind</th>
                <th scope="col">State</th>
              </tr>
            </thead>
            <tbody>
              {bmc.items.map((i) => {
                const w = stateWords(i.state);
                return (
                  <tr key={`${i.kind}:${i.label}`}>
                    <td>{i.label}</td>
                    <td className="text-muted">{KIND_LABELS[i.kind] ?? i.kind}</td>
                    <td>
                      <span className="inline-flex items-center gap-1.5">
                        <Dot tone={w.tone} />
                        <span className="font-medium">{w.label}</span>
                      </span>
                      {i.detail && <p className="text-xs text-muted">{i.detail}</p>}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
      {read && bmc.items.length === 0 && <p className="text-sm text-muted">The controller reported no temperatures, fans or power supplies.</p>}
      {read && (
        <div>
          <h4 className="mb-1.5 text-sm font-semibold">Event log</h4>
          {bmc.events.length === 0 ? (
            <p className="text-sm text-muted">The controller's log has no entries.</p>
          ) : (
            <ul className="flex flex-col gap-1.5 text-sm">
              {bmc.events.map((e, i) => (
                <li key={`${e.created}:${i}`} className="flex flex-wrap items-baseline gap-x-2">
                  <Badge tone={SEVERITY[e.severity].tone}>{SEVERITY[e.severity].label}</Badge>
                  <span className="text-xs text-muted">{formatDateTime(e.created)}</span>
                  <span>{e.message}</span>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}
    </div>
  );
}
