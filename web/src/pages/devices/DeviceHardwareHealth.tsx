// A device's hardware health beyond its disks (ADR-0065, slices 2 to 8), on the Hardware tab below the Disks card: memory
// modules, hardware errors, batteries, temperatures and fans, RAID arrays, power supplies and the management controller.
// Each card says what it could not read, and why, in the same five states as the disks: a virtual machine is Unsupported,
// never Healthy. A battery, a temperature and an error count have a history (slice 6), and the agent can be asked to read
// at once when the tab opens (slice 7).
import { useQueryClient } from "@tanstack/react-query";
import { useEffect, useMemo, useState, type ReactNode } from "react";
import { api } from "../../api/client";
import { useApi, useList } from "../../api/hooks";
import type { Device, HardwareItem, HardwarePoint, HardwareTrend } from "../../api/types";
import { TimeChart } from "../../components/TimeChart";
import { Badge, Card, Dot, EmptyState, InlineError, KeyValueList, Mono, Spinner, TableWrap } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { deviceHardwareHealth, stateWords } from "./diskHealthText";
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
  metricUnit,
  ofKind,
  supplySourceText,
  supplyStatusText,
  trendText,
  wasRead,
} from "./hardwareHealthText";
import { DiagnosticsCard, HardwareRaidCard } from "./HardwareRaidCards";
import { BmcCard } from "./BmcCard";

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

/** The Devices list's hardware column: the label of the rest of a device's hardware, as the disk column's. */
export function HardwareHealthCell({ device }: { device: Pick<Device, "hardwareHealth"> }) {
  const h = deviceHardwareHealth(device.hardwareHealth);
  if (!device.hardwareHealth) {
    return (
      <span className="text-muted" title={h.title}>
        {h.label}
      </span>
    );
  }
  return (
    <Badge tone={h.tone} title={h.title}>
      {h.label}
    </Badge>
  );
}

/**
 * Opening the Hardware tab asks the agent for a reading at once (no button: data loads by itself). The server allows one
 * in 5 minutes and answers "too soon" otherwise; that, and any other failure, is not shown: the cards keep the latest
 * reading, which the agent refreshes every 30 minutes anyway.
 */
function useReadOnOpen(device: Pick<Device, "id" | "agent">) {
  const qc = useQueryClient();
  const deviceId = device.id;
  const hasAgent = device.agent !== null;
  useEffect(() => {
    if (!hasAgent) return;
    let live = true;
    api
      .post(`/devices/${deviceId}/hardware-health/read`)
      .then(() => {
        if (live) void qc.invalidateQueries({ queryKey: [`/devices/${deviceId}/hardware-health`] });
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [deviceId, hasAgent, qc]);
}

/** The hardware health cards of a device. Shows one card saying so when the agent has reported none. */
export function HardwareHealthCards({ device }: { device: Pick<Device, "id" | "organizationId" | "siteId" | "agent"> }) {
  const deviceId = device.id;
  useReadOnOpen(device);
  const q = useList<HardwareItem>(`/devices/${deviceId}/hardware-health`, undefined, { refetchInterval: 60_000 });
  if (q.isPending || q.isError) return null;
  const items = q.items;
  if (items.length === 0) {
    return (
      <>
        <Card title="Memory, batteries, errors and sensors">
          <p className="text-sm text-muted">
            Not reported yet. The agent reports memory modules, batteries, hardware errors, temperatures, fans, RAID arrays and power supplies from the
            release that adds them, every 30 minutes.
          </p>
        </Card>
        <BmcCard deviceId={deviceId} />
      </>
    );
  }
  const raid = ofKind(items, "raid");
  const newest = items.reduce((at, i) => (i.receivedAt > at ? i.receivedAt : at), "");
  return (
    <>
      <p className="text-xs text-muted">
        The agent reads memory, batteries, errors, sensors and power supplies every 30 minutes, and again when you open this tab. Latest reading{" "}
        {formatRelative(newest)}.
      </p>
      <MemoryCard items={items} />
      <MemoryErrorsCard items={items} deviceId={deviceId} />
      <BatteriesCard items={items} deviceId={deviceId} />
      <SensorsCard items={items} deviceId={deviceId} />
      <PowerCard items={items} />
      {wasRead(raid.section) && <RaidCard items={items} />}
      <HardwareRaidCard items={items} />
      <DiagnosticsCard items={items} />
      <BmcCard deviceId={deviceId} />
    </>
  );
}

/** A "History" toggle for a row that has one (battery, a temperature, an error count). */
function HistoryToggle({ open, onToggle, label }: { open: boolean; onToggle: () => void; label: string }) {
  return (
    <button
      type="button"
      aria-expanded={open}
      aria-label={`${open ? "Hide" : "Show"} the history of ${label}`}
      onClick={onToggle}
      className="mt-0.5 rounded-sm text-xs font-medium text-accent hover:underline"
    >
      {open ? "Hide history" : "History"}
    </button>
  );
}

const DAYS = 30;

/** The last 30 days of one thing: a chart, and in a sentence what it did. */
function TrendPanel({ deviceId, item }: { deviceId: string; item: HardwareItem }) {
  const q = useApi<HardwareTrend>(`/devices/${deviceId}/hardware-health/history`, { kind: item.kind, key: item.key, days: DAYS });
  const unit = metricUnit(item);
  const points = q.data?.points;
  const range = useMemo(() => {
    const to = new Date();
    return { from: new Date(to.getTime() - DAYS * 86_400_000).toISOString(), to: to.toISOString() };
  }, [q.dataUpdatedAt]);
  const top = points?.length ? Math.max(...points.map((p) => p.metric)) : 0;
  // The axis runs from 0 to a round number above the highest value.
  const max = Math.max(10, Math.ceil((top * 1.2) / 10) * 10);
  return (
    <div className="px-4 py-3">
      {q.isPending && <Spinner />}
      {q.isError && <InlineError error={q.error} />}
      {q.data && points && (
        <>
          <p className="mb-2 text-sm">{trendText(item.kind, points, q.data.change, DAYS)}</p>
          {points.length > 1 && (
            <TimeChart<HardwarePoint>
              data={points}
              series={[{ key: "metric", label: item.kind === "battery" ? "Wear" : item.label, color: "var(--series-1)", value: (p) => p.metric }]}
              from={range.from}
              to={range.to}
              stepSeconds={36 * 3600}
              label={`${item.label}, last ${DAYS} days`}
              format={(v) => `${Math.round(v * 10) / 10}${unit}`}
              max={max}
              height={160}
            />
          )}
          <p className="mt-1 text-xs text-muted">One point an hour for the last week, then one a day (the day&rsquo;s highest). Gaps are times the agent did not report.</p>
        </>
      )}
    </div>
  );
}

/** A table row's history row, spanning the table. */
function TrendRow({ deviceId, item, cols }: { deviceId: string; item: HardwareItem; cols: number }) {
  return (
    <tr>
      <td colSpan={cols} className="!p-0">
        <TrendPanel deviceId={deviceId} item={item} />
      </td>
    </tr>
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

function MemoryErrorsCard({ items, deviceId }: { items: HardwareItem[]; deviceId: string }) {
  const [shown, setShown] = useState<string | null>(null);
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
                <FragmentRows key={c.key}>
                  <tr>
                    <td className="font-medium whitespace-nowrap">
                      {c.key}
                      {c.label && <span className="block text-xs font-normal text-muted">{c.label}</span>}
                    </td>
                    <td className="whitespace-nowrap">
                      {counterText(c.facts)}
                      {!c.key.includes("/") && (
                        <span className="block">
                          <HistoryToggle open={shown === c.key} onToggle={() => setShown(shown === c.key ? null : c.key)} label={c.key} />
                        </span>
                      )}
                    </td>
                    <td>
                      <ItemState item={c} />
                    </td>
                  </tr>
                  {shown === c.key && <TrendRow deviceId={deviceId} item={c} cols={3} />}
                </FragmentRows>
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

function BatteriesCard({ items, deviceId }: { items: HardwareItem[]; deviceId: string }) {
  const [shown, setShown] = useState<string | null>(null);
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
                  <FragmentRows key={x.key}>
                  <tr>
                    <td className="font-medium">
                      {x.label}
                      <span className="block text-xs font-normal text-muted">
                        {[x.facts.manufacturer, x.facts.model, x.facts.chemistry].filter(Boolean).join(" · ") || batteryStatusText(x.facts.status)}
                      </span>
                      {typeof x.facts.wear === "number" && (
                        <HistoryToggle open={shown === x.key} onToggle={() => setShown(shown === x.key ? null : x.key)} label={x.label} />
                      )}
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
                  {shown === x.key && <TrendRow deviceId={deviceId} item={x} cols={6} />}
                  </FragmentRows>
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

function SensorsCard({ items, deviceId }: { items: HardwareItem[]; deviceId: string }) {
  const [shown, setShown] = useState<string | null>(null);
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
                  <FragmentRows key={x.key}>
                  <tr>
                    <td className="font-medium">
                      {x.label}
                      {typeof x.facts.chip === "string" && x.facts.chip && <span className="block text-xs font-normal text-muted">{x.facts.chip}</span>}
                      {kind === "temperature" && v?.state === "read" && (
                        <HistoryToggle open={shown === x.key} onToggle={() => setShown(shown === x.key ? null : x.key)} label={x.label} />
                      )}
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
                  {shown === x.key && <TrendRow deviceId={deviceId} item={x} cols={4} />}
                  </FragmentRows>
                );
              })}
            </tbody>
          </table>
        </TableWrap>
      )}
      {s.section.detail && wasRead(s.section) && <p className="border-t border-line px-4 py-3 text-xs text-muted">{s.section.detail}</p>}
      <p className="border-t border-line px-4 py-3 text-xs text-muted">
        Read from the system&rsquo;s own sensors and, on a server, its management controller, as of {formatRelative(s.section.receivedAt)}. Windows shows
        processor temperatures and fan speeds only through a kernel driver, which EasyRMM does not install; a graphics card&rsquo;s temperature shows
        where its driver gives one.
      </p>
    </Card>
  );
}

/** Keeps a table row and the history row under it together. */
function FragmentRows({ children }: { children: ReactNode }) {
  return <>{children}</>;
}

/** Power supplies, with the management controller they may be read through. */
function PowerCard({ items }: { items: HardwareItem[] }) {
  const p = ofKind(items, "psu");
  const c = ofKind(items, "controller").section;
  if (!p.section && !c) return null;
  return (
    <Card title="Power supplies and management controller" padded={false}>
      {p.section && !wasRead(p.section) && <NotRead section={p.section} />}
      {p.section && wasRead(p.section) && (
        <TableWrap className="rounded-none border-0">
          <table className="table-base">
            <thead>
              <tr>
                <Th>Power supply</Th>
                <Th>State</Th>
                <Th className="hidden sm:table-cell">Status</Th>
                <Th className="hidden text-right sm:table-cell">Rated</Th>
                <Th className="hidden md:table-cell">Read from</Th>
              </tr>
            </thead>
            <tbody>
              {p.things.map((x) => (
                <tr key={x.key}>
                  <td className="font-medium">
                    {x.label}
                    {Boolean(x.facts.manufacturer || x.facts.model) && (
                      <span className="block text-xs font-normal text-muted">{[x.facts.manufacturer, x.facts.model].filter(Boolean).join(" ")}</span>
                    )}
                  </td>
                  <td>
                    <ItemState item={x} />
                  </td>
                  <td className="hidden whitespace-nowrap sm:table-cell">{supplyStatusText(x.facts.status)}</td>
                  <td className="hidden text-right whitespace-nowrap tabular-nums sm:table-cell">
                    {Number(x.facts.maxWatts) > 0 ? `${Number(x.facts.maxWatts).toLocaleString()} W` : dash}
                  </td>
                  <td className="hidden text-xs text-muted md:table-cell">{supplySourceText(x.facts.source)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </TableWrap>
      )}
      {c && (
        <div className={p.section ? "border-t border-line px-4 py-3" : "px-4 py-3"}>
          <p className="mb-1 text-xs font-medium text-muted">Management controller (BMC)</p>
          {wasRead(c) ? (
            <KeyValueList
              narrow
              items={[
                ["Reached through", "The IPMI device, from inside this computer"],
                ["Maker", String(c.facts.vendor || "") || <span key="v" className="text-muted">Not known</span>],
                ["Firmware", c.facts.firmware ? <Mono key="f">{String(c.facts.firmware)}</Mono> : dash],
                ["Redfish", c.facts.redfishHostInterface ? "Offered to this computer, which needs credentials EasyRMM does not have" : "Not offered"],
              ]}
            />
          ) : (
            <ItemState item={c} />
          )}
          {c.detail && wasRead(c) && <p className="mt-1 text-xs text-muted">{c.detail}</p>}
        </div>
      )}
      <p className="border-t border-line px-4 py-3 text-xs text-muted">
        A power supply&rsquo;s status from the firmware is as the firmware last set it, and need not follow a failure while the computer runs; the
        controller&rsquo;s is read at each reading. EasyRMM reads the controller from inside the computer only, and never installs a vendor tool.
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
