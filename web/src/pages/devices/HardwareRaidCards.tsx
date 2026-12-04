// Hardware RAID controllers and the results of Windows' volume scan and memory test (ADR-0065, slices 7 and 8), on the
// Hardware tab. The controllers are read through the maker's tool (StorCLI, PERCCLI) where an operator installed it;
// the results are what the server read from a run's output. The rules are server/internal/hardware/hwraid.go and
// server/internal/diskselftest/parse.go.
import type { ReactNode } from "react";
import type { HardwareItem } from "../../api/types";
import { Card, Dot, TableWrap } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { stateWords } from "./diskHealthText";
import { hwReasonText, ofKind, wasRead } from "./hardwareHealthText";

const dash = <span className="text-muted">—</span>;

function State({ item }: { item: Pick<HardwareItem, "state" | "reason" | "detail"> }) {
  const words = stateWords(item.state);
  const why = hwReasonText(item.reason);
  return (
    <div>
      <p className="flex items-start gap-1.5">
        <span className="pt-1.5">
          <Dot tone={words.tone} />
        </span>
        <span>
          <span className="font-medium">{words.label}</span>
          {why && <span className="text-muted">: {why}</span>}
        </span>
      </p>
      {item.detail && <p className="text-xs text-muted">{item.detail}</p>}
    </div>
  );
}

/** A count the tool may not have given: the server keeps -1 for "not known", which is never shown as zero. */
function counter(v: unknown): ReactNode {
  return typeof v === "number" && v >= 0 ? v.toLocaleString() : dash;
}

const text = (v: unknown): string => (typeof v === "string" ? v : "");

/** RAID controllers, their virtual drives and physical drives. Shown when a controller was found or one is behind a disk. */
export function HardwareRaidCard({ items }: { items: HardwareItem[] }) {
  const ctl = ofKind(items, "raid_controller");
  if (!ctl.section) return null;
  const vols = ofKind(items, "raid_volume").things;
  const drives = ofKind(items, "raid_drive").things;
  return (
    <Card title="Hardware RAID controllers" padded={false}>
      {!wasRead(ctl.section) ? (
        <div className="px-4 py-3 text-sm">
          <State item={ctl.section} />
          {ctl.section.reason === "no_raid_tool" && ctl.section.detail === "" && (
            <p className="text-xs text-muted">Install StorCLI (Broadcom) or PERCCLI (Dell) on the computer; EasyRMM does not install it.</p>
          )}
        </div>
      ) : (
        <>
          {ctl.things.map((c) => (
            <div key={c.key} className="border-b border-line px-4 py-3 text-sm last:border-b-0">
              <p className="font-medium">{c.label}</p>
              <State item={c} />
              <p className="mt-1 text-xs text-muted">
                Cache memory errors: {counter(c.facts.memoryCorrectable)} corrected, {counter(c.facts.memoryUncorrectable)} uncorrectable.
                {text(c.facts.battery) ? ` Battery or cache vault: ${text(c.facts.battery)}.` : ""}
              </p>
            </div>
          ))}
          {vols.length > 0 && (
            <TableWrap className="rounded-none border-0 border-t border-line">
              <table className="table-base">
                <thead>
                  <tr>
                    <th scope="col">Virtual drive</th>
                    <th scope="col">State</th>
                    <th scope="col" className="hidden sm:table-cell">
                      Level
                    </th>
                    <th scope="col" className="hidden text-right sm:table-cell">
                      Size
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {vols.map((v) => (
                    <tr key={v.key}>
                      <td className="font-medium whitespace-nowrap">{v.label}</td>
                      <td>
                        <State item={v} />
                      </td>
                      <td className="hidden whitespace-nowrap sm:table-cell">{text(v.facts.type) || dash}</td>
                      <td className="hidden text-right whitespace-nowrap tabular-nums sm:table-cell">{text(v.facts.size) || dash}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
          {drives.length > 0 && (
            <TableWrap className="rounded-none border-0 border-t border-line">
              <table className="table-base">
                <thead>
                  <tr>
                    <th scope="col">Drive</th>
                    <th scope="col">State</th>
                    <th scope="col" className="hidden sm:table-cell">
                      Kind
                    </th>
                    <th scope="col" className="hidden text-right md:table-cell">
                      Media errors
                    </th>
                    <th scope="col" className="hidden text-right md:table-cell">
                      Predicted failures
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {drives.map((d) => (
                    <tr key={d.key}>
                      <td className="font-medium">{d.label}</td>
                      <td>
                        <State item={d} />
                      </td>
                      <td className="hidden whitespace-nowrap sm:table-cell">{[text(d.facts.interface), text(d.facts.media), text(d.facts.size)].filter(Boolean).join(" ") || dash}</td>
                      <td className="hidden text-right whitespace-nowrap tabular-nums md:table-cell">{counter(d.facts.mediaErrors)}</td>
                      <td className="hidden text-right whitespace-nowrap tabular-nums md:table-cell">{counter(d.facts.predictiveFailures)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          )}
        </>
      )}
      <p className="border-t border-line px-4 py-3 text-xs text-muted">
        Read-only, through the maker&rsquo;s own tool (StorCLI or PERCCLI) where it is installed. A state the tool did not give shows as a dash, never as zero.
      </p>
    </Card>
  );
}

/** What the last Windows volume scan and memory test found, kept from the run's output. */
export function DiagnosticsCard({ items }: { items: HardwareItem[] }) {
  const rows = items.filter((i) => i.kind === "diagnostic");
  if (rows.length === 0) return null;
  return (
    <Card title="Volume scan and memory test" padded={false}>
      <TableWrap className="rounded-none border-0">
        <table className="table-base">
          <thead>
            <tr>
              <th scope="col">Test</th>
              <th scope="col">Result</th>
              <th scope="col" className="hidden sm:table-cell">
                When
              </th>
            </tr>
          </thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.key}>
                <td className="font-medium whitespace-nowrap">{r.label}</td>
                <td>
                  <State item={r} />
                </td>
                <td className="hidden whitespace-nowrap text-xs text-muted sm:table-cell">{formatRelative(r.receivedAt)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
      <p className="border-t border-line px-4 py-3 text-xs text-muted">
        Read from the output of the run you started. A memory test that found errors counts as a hardware error.
      </p>
    </Card>
  );
}
