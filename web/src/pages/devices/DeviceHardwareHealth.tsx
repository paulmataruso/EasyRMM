// A device's hardware health beyond its disks (ADR-0065, slices 2 to 5), on the Hardware tab below the Disks card: memory
// modules, hardware errors, batteries, temperatures and fans, RAID arrays. Each card says what it could not read, and why,
// in the same five states as the disks: a virtual machine is Unsupported, never Healthy.
import type { ReactNode } from "react";
import { useList } from "../../api/hooks";
import type { HardwareItem } from "../../api/types";
import { Card, Dot, EmptyState, KeyValueList, Mono, TableWrap } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { stateWords } from "./diskHealthText";
import {
  arrayActionText,
  batteryStatusText,
  capacityText,
  counterText,
  factOf,
  factText,
  factWhy,
  hwReasonText,
  latestEventText,
  memorySize,
  ofKind,
  wasRead,
} from "./hardwareHealthText";

const dash = <span className="text-muted">—</span>;

/** A state in a word or two with a dot in its tone: "Healthy", "Unsupported: this computer has no battery". */
export function ItemState({ item }: { item: Pick<HardwareItem, "state" | "reason" | "detail"> }) {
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

/** What a card shows for a section that was not read: its state and reason, in place of a list. */
function NotRead({ section }: { section: HardwareItem }) {
  return (
    <div className="px-4 py-3 text-sm">
      <ItemState item={section} />
    </div>
  );
}

function Empty({ title, children }: { title: string; children: ReactNode }) {
  return (
    <EmptyState title={title} compact>
      {children}
    </EmptyState>
  );
}

function Th({ children, className }: { children?: ReactNode; className?: string }) {
  return (
    <th scope="col" className={className}>
      {children}
    </th>
  );
}

/** The hardware health cards of a device. Shows one card saying so when the agent has reported none. */
export function HardwareHealthCards({ deviceId }: { deviceId: string }) {
  const q = useList<HardwareItem>(`/devices/${deviceId}/hardware-health`, undefined, { refetchInterval: 60_000 });
  if (q.isPending || q.isError) return null;
  const items = q.items;
  if (items.length === 0) {
    return (
      <Card title="Memory, batteries, errors and sensors">
        <p className="text-sm text-muted">
          Not reported yet. The agent reports memory modules, batteries, hardware errors, temperatures, fans and RAID arrays from the release that
          adds them, every 30 minutes.
        </p>
      </Card>
    );
  }
  const raid = ofKind(items, "raid");
  return (
    <>
      <MemoryCard items={items} />
      <MemoryErrorsCard items={items} />
      <BatteriesCard items={items} />
      <SensorsCard items={items} />
      {wasRead(raid.section) && <RaidCard items={items} />}
    </>
  );
}

function MemoryCard({ items }: { items: HardwareItem[] }) {
  const mem = ofKind(items, "memory");
  const board = ofKind(items, "board").section;
  const modules = ofKind(items, "memory_module").things;
  const slots = typeof mem.section?.facts.slots === "number" ? mem.section.facts.slots : 0;
  const empty = typeof mem.section?.facts.emptySlots === "number" ? mem.section.facts.emptySlots : 0;
  const ecc = typeof mem.section?.facts.ecc === "string" ? mem.section.facts.ecc : "";
  const total = modules.reduce((n, m) => n + (typeof m.facts.sizeMb === "number" ? m.facts.sizeMb : 0), 0);
  return (
    <Card title="Memory modules and motherboard" padded={false}>
      {!mem.section ? (
        <Empty title="Not reported">The agent has not sent memory modules.</Empty>
      ) : !wasRead(mem.section) ? (
        <NotRead section={mem.section} />
      ) : (
        <>
          <div className="px-4 py-3">
            <KeyValueList
              narrow
              items={[
                ["Installed", modules.length ? `${memorySize(total)} in ${modules.length} of ${slots || modules.length + empty} slots` : "No module reported"],
                ["Error correction", ecc ? ecc.charAt(0).toUpperCase() + ecc.slice(1) : <span key="e" className="text-muted">Not reported</span>],
              ]}
            />
            {mem.section.detail && <p className="mt-1 text-xs text-muted">{mem.section.detail}</p>}
          </div>
          {modules.length > 0 && (
            <TableWrap className="rounded-none border-0 border-t border-line">
              <table className="table-base">
                <thead>
                  <tr>
                    <Th>Slot</Th>
                    <Th className="text-right">Size</Th>
                    <Th>Type</Th>
                    <Th className="hidden text-right sm:table-cell">Speed</Th>
                    <Th className="hidden md:table-cell">Maker</Th>
                    <Th className="hidden md:table-cell">Part number</Th>
                  </tr>
                </thead>
                <tbody>
                  {modules.map((m) => {
                    const speed = Number(m.facts.configuredSpeedMts) || Number(m.facts.speedMts);
                    return (
                      <tr key={m.key}>
                        <td className="font-medium whitespace-nowrap">{m.label}</td>
                        <td className="text-right whitespace-nowrap tabular-nums">{memorySize(Number(m.facts.sizeMb))}</td>
                        <td className="whitespace-nowrap">{[m.facts.type, m.facts.formFactor].filter(Boolean).join(" ") || dash}</td>
                        <td className="hidden text-right whitespace-nowrap tabular-nums sm:table-cell">{speed ? `${speed.toLocaleString()} MT/s` : dash}</td>
                        <td className="hidden md:table-cell">{String(m.facts.manufacturer || "") || dash}</td>
                        <td className="hidden md:table-cell">{m.facts.partNumber ? <Mono>{String(m.facts.partNumber)}</Mono> : dash}</td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </TableWrap>
          )}
        </>
      )}
      {board && wasRead(board) && (
        <div className="border-t border-line px-4 py-3">
          <KeyValueList
            narrow
            items={[
              ["Motherboard", [board.facts.manufacturer, board.facts.product].filter(Boolean).join(" ") || <span key="b" className="text-muted">Not reported</span>],
              ["Version", String(board.facts.version || "") || dash],
            ]}
          />
        </div>
      )}
    </Card>
  );
}

function MemoryErrorsCard({ items }: { items: HardwareItem[] }) {
  const mem = ofKind(items, "memory_errors");
  const whea = ofKind(items, "whea").section;
  if (!mem.section && !whea) return null;
  const latest = whea && wasRead(whea) ? latestEventText(whea.facts) : null;
  return (
    <Card title="Hardware errors" padded={false}>
      {mem.section && !wasRead(mem.section) && <NotRead section={mem.section} />}
      {mem.section && wasRead(mem.section) && (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <Th>Memory</Th>
                <Th>Errors since the computer started</Th>
                <Th>State</Th>
              </tr>
            </thead>
            <tbody>
              {mem.things.map((c) => (
                <tr key={c.key}>
                  <td className="font-medium whitespace-nowrap">
                    {c.key}
                    {c.label && <span className="block text-xs font-normal text-muted">{c.label}</span>}
                  </td>
                  <td className="whitespace-nowrap">{counterText(c.facts)}</td>
                  <td>
                    <ItemState item={c} />
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {whea && (
        <div className={mem.section ? "border-t border-line px-4 py-3" : "px-4 py-3"}>
          <p className="mb-1 text-xs font-medium text-muted">Windows hardware error events (WHEA), last 7 days</p>
          {wasRead(whea) ? (
            <>
              <p className="text-sm">{counterText(whea.facts)}</p>
              {latest && <p className="text-xs text-muted">Newest: {latest}</p>}
              {whea.state !== "reported" || whea.detail ? <ItemState item={whea} /> : null}
            </>
          ) : (
            <ItemState item={whea} />
          )}
        </div>
      )}
    </Card>
  );
}

function BatteriesCard({ items }: { items: HardwareItem[] }) {
  const b = ofKind(items, "battery");
  if (!b.section) return null;
  const ac = b.section.facts.acOnline;
  return (
    <Card title="Batteries" padded={false}>
      {!wasRead(b.section) ? (
        <NotRead section={b.section} />
      ) : (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <Th>Battery</Th>
                <Th>State</Th>
                <Th className="text-right">Wear</Th>
                <Th className="hidden text-right sm:table-cell">Full charge / design</Th>
                <Th className="hidden text-right md:table-cell">Cycles</Th>
                <Th className="hidden text-right md:table-cell">Charge</Th>
              </tr>
            </thead>
            <tbody>
              {b.things.map((x) => {
                const unit = x.facts.unit;
                const wear = typeof x.facts.wear === "number" ? `${x.facts.wear}%` : null;
                const cycles = factOf(x.facts, "cycles");
                const charge = factOf(x.facts, "chargePercent");
                return (
                  <tr key={x.key}>
                    <td className="font-medium">
                      {x.label}
                      <span className="block text-xs font-normal text-muted">
                        {[x.facts.manufacturer, x.facts.model, x.facts.chemistry].filter(Boolean).join(" · ") || batteryStatusText(x.facts.status)}
                      </span>
                    </td>
                    <td>
                      <ItemState item={x} />
                    </td>
                    <td className="text-right whitespace-nowrap tabular-nums">{wear ?? dash}</td>
                    <td className="hidden text-right whitespace-nowrap tabular-nums sm:table-cell">
                      {capacityText(factOf(x.facts, "fullCapacity"), unit)} / {capacityText(factOf(x.facts, "designCapacity"), unit)}
                    </td>
                    <td className="hidden text-right whitespace-nowrap tabular-nums md:table-cell" title={factWhy(cycles)}>
                      {factText(cycles, "", "Not counted")}
                    </td>
                    <td className="hidden text-right whitespace-nowrap tabular-nums md:table-cell" title={factWhy(charge)}>
                      {factText(charge, "%")}
                      <span className="block text-xs text-muted">{batteryStatusText(x.facts.status)}</span>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
      {wasRead(b.section) && typeof ac === "boolean" && (
        <p className="border-t border-line px-4 py-3 text-xs text-muted">{ac ? "Plugged in." : "Running on battery."}</p>
      )}
    </Card>
  );
}

function SensorsCard({ items }: { items: HardwareItem[] }) {
  const s = ofKind(items, "sensor");
  if (!s.section) return null;
  const temps = s.things.filter((x) => x.facts.sensor === "temperature");
  const fans = s.things.filter((x) => x.facts.sensor === "fan");
  const throttle = s.things.filter((x) => x.facts.sensor === "throttle");
  return (
    <Card title="Temperatures and fans" padded={false}>
      {!wasRead(s.section) ? (
        <NotRead section={s.section} />
      ) : (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <Th>Sensor</Th>
                <Th className="text-right">Reading</Th>
                <Th className="hidden text-right sm:table-cell">High / critical</Th>
                <Th>State</Th>
              </tr>
            </thead>
            <tbody>
              {[...temps, ...fans, ...throttle].map((x) => {
                const v = factOf(x.facts, "value");
                const kind = x.facts.sensor;
                const unit = kind === "temperature" ? " °C" : kind === "fan" ? " RPM" : "";
                return (
                  <tr key={x.key}>
                    <td className="font-medium">
                      {x.label}
                      {typeof x.facts.chip === "string" && x.facts.chip && <span className="block text-xs font-normal text-muted">{x.facts.chip}</span>}
                    </td>
                    <td className="text-right whitespace-nowrap tabular-nums" title={factWhy(v)}>
                      {factText(v, unit)}
                    </td>
                    <td className="hidden text-right whitespace-nowrap tabular-nums sm:table-cell">
                      {kind === "temperature" ? `${factText(factOf(x.facts, "high"), " °C")} / ${factText(factOf(x.facts, "critical"), " °C")}` : dash}
                    </td>
                    <td>
                      <ItemState item={x} />
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
      <p className="border-t border-line px-4 py-3 text-xs text-muted">
        Read from the system&rsquo;s own sensors, as of {formatRelative(s.section.receivedAt)}. Windows shows processor temperatures and fan speeds
        only through a kernel driver, which EasyRMM does not install.
      </p>
    </Card>
  );
}

function RaidCard({ items }: { items: HardwareItem[] }) {
  const r = ofKind(items, "raid");
  return (
    <Card title="Software RAID" padded={false}>
      <TableWrap className="rounded-none border-0">
        <table className="table-base">
          <thead>
            <tr>
              <Th>Array</Th>
              <Th>State</Th>
              <Th className="hidden sm:table-cell">Level</Th>
              <Th className="hidden text-right sm:table-cell">Members missing</Th>
              <Th className="hidden md:table-cell">Doing</Th>
            </tr>
          </thead>
          <tbody>
            {r.things.map((a) => (
              <tr key={a.key}>
                <td className="font-medium whitespace-nowrap">{a.label}</td>
                <td>
                  <ItemState item={a} />
                </td>
                <td className="hidden whitespace-nowrap sm:table-cell">{String(a.facts.level || "") || dash}</td>
                <td className="hidden text-right whitespace-nowrap tabular-nums sm:table-cell">
                  {Number(a.facts.degraded)} of {Number(a.facts.devices)}
                </td>
                <td className="hidden whitespace-nowrap md:table-cell">{arrayActionText(a.facts)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </TableWrap>
      <p className="border-t border-line px-4 py-3 text-xs text-muted">
        Linux software RAID (md). Arrays on a hardware controller show only as &ldquo;behind a RAID controller&rdquo; on their disks.
      </p>
    </Card>
  );
}
