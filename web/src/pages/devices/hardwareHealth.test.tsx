import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import type { HardwareItem } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { conditionText, valueText } from "../alerts/alertText";
import { arrayActionText, capacityText, counterText, factOf, factText, hwReasonText, memorySize } from "./hardwareHealthText";

const T = "2026-11-01T10:00:00Z";
const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const SERVER = device("d1", "DB-01", { platform: "linux", osDescription: "Debian GNU/Linux 13 (trixie)", agent: AGENT });

function item(kind: HardwareItem["kind"], key: string, extra: Partial<HardwareItem> = {}): HardwareItem {
  return { kind, key, label: key, state: "reported", reason: "", detail: "", facts: {}, receivedAt: T, ...extra };
}
const read = (value: number) => ({ state: "read", value });

function routes(items: HardwareItem[]) {
  return {
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] })),
    "GET /devices/:id": ok(SERVER),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/hardware-health": ok({ items }),
  } as Parameters<typeof installFakeApi>[0];
}

const card = async (name: string) => (await screen.findByRole("heading", { name })).closest("section") as HTMLElement;

describe("the hardware health cards", () => {
  it("says when the agent has reported none", async () => {
    installFakeApi(routes([]));
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Memory, batteries, errors and sensors");
    expect(c).toHaveTextContent("Not reported yet");
  });

  it("shows a virtual machine as unsupported with the reason, never healthy", async () => {
    const vm = { state: "unsupported" as const, reason: "virtual_machine", detail: "A virtual machine has no hardware of its own to read: kvm." };
    installFakeApi(
      routes([
        item("battery", "", vm),
        item("memory_errors", "", vm),
        item("sensor", "", vm),
        item("memory", "", { facts: { ecc: "none", slots: 1, emptySlots: 0 }, detail: "Described by the hypervisor (kvm), not real modules." }),
        item("memory_module", "DIMM 0", { facts: { sizeMb: 4096, speedMts: 0, configuredSpeedMts: 0, type: "", formFactor: "DIMM", manufacturer: "QEMU", partNumber: "" } }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    for (const name of ["Batteries", "Hardware errors", "Temperatures and fans"]) {
      const c = await card(name);
      expect(c).toHaveTextContent("Unsupported: a virtual machine has no hardware of its own to read");
      expect(c).not.toHaveTextContent("Healthy");
    }
    const mem = await card("Memory modules and motherboard");
    expect(mem).toHaveTextContent("Described by the hypervisor (kvm), not real modules.");
    expect(within(mem).getByRole("cell", { name: "4 GB" })).toBeInTheDocument();
    expect(mem).toHaveTextContent("None");
  });

  it("shows a worn battery with its wear, capacity and cycles, and what it could not read", async () => {
    installFakeApi(
      routes([
        item("battery", "", { facts: { acOnline: false } }),
        item("battery", "BAT0", {
          state: "warning",
          detail: "Holds 53% of its design capacity: 47% worn. Plan to replace it.",
          facts: {
            unit: "mWh",
            status: "discharging",
            manufacturer: "SMP",
            model: "01AV430",
            wear: 47,
            designCapacity: read(57000),
            fullCapacity: read(30000),
            cycles: { state: "unsupported", reason: "not_kept" },
            chargePercent: read(87),
          },
        }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Batteries");
    const row = within(c).getAllByRole("row")[1]!;
    expect(row).toHaveTextContent("BAT0");
    expect(row).toHaveTextContent("Warning");
    expect(row).toHaveTextContent("47%");
    expect(row).toHaveTextContent("30,000 mWh / 57,000 mWh");
    expect(row).toHaveTextContent("Not counted");
    expect(row).toHaveTextContent("87%");
    expect(row).toHaveTextContent("On battery");
    expect(c).toHaveTextContent("Running on battery.");
  });

  it("lists memory error counts and Windows hardware error events", async () => {
    installFakeApi(
      routes([
        item("memory_errors", ""),
        item("memory_errors", "mc0", { label: "", state: "failing", detail: "3 uncorrected memory errors since the computer started.", facts: { corrected: read(5), uncorrected: read(3) } }),
        item("whea", "", { state: "warning", detail: "12 corrected hardware errors in the System log in the last 7 days.", facts: { corrected: read(12), uncorrected: read(0), latestId: 19, latestAt: T } }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Hardware errors");
    expect(c).toHaveTextContent("5 corrected, 3 uncorrected");
    expect(c).toHaveTextContent("Failing");
    expect(c).toHaveTextContent("12 corrected, 0 uncorrected");
    expect(c).toHaveTextContent("Newest: Event 19");
  });

  it("shows sensors with their limits, a faulty fan as failing, and RAID arrays", async () => {
    installFakeApi(
      routes([
        item("sensor", ""),
        item("sensor", "temperature:coretemp/Package id 0", {
          label: "Package id 0",
          state: "healthy",
          facts: { sensor: "temperature", chip: "coretemp", value: read(54), high: read(100), critical: read(105), fault: false },
        }),
        item("sensor", "fan:nct6775/fan2", {
          label: "fan2",
          state: "failing",
          detail: "The fan controller reports this fan as faulty.",
          facts: { sensor: "fan", chip: "nct6775", value: read(0), fault: true },
        }),
        item("raid", ""),
        item("raid", "md0", { state: "failing", detail: "1 of 2 members missing.", facts: { level: "raid1", devices: 2, degraded: 1, active: true, action: "recover", progress: 5 } }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    const s = await card("Temperatures and fans");
    expect(s).toHaveTextContent("54 °C");
    expect(s).toHaveTextContent("100 °C / 105 °C");
    expect(s).toHaveTextContent("0 RPM");
    expect(s).toHaveTextContent("The fan controller reports this fan as faulty.");
    const r = await card("Software RAID");
    expect(r).toHaveTextContent("md0");
    expect(r).toHaveTextContent("1 of 2");
    expect(r).toHaveTextContent("Rebuilding, 5% done");
    expect(r).toHaveTextContent("Failing");
  });
});

describe("hardware health words", () => {
  it("reads facts and says why one was not read", () => {
    expect(factOf({ a: read(3) }, "a")).toEqual({ state: "read", value: 3 });
    expect(factOf({}, "a")).toBeNull();
    expect(factOf({ a: { state: "bogus" } }, "a")).toEqual({ state: "unknown", reason: "invalid_report" });
    expect(factText(factOf({ a: read(1200) }, "a"), " RPM")).toBe("1,200 RPM");
    expect(factText(factOf({ a: { state: "unsupported", reason: "not_kept" } }, "a"))).toBe("Not kept");
    expect(factText(factOf({ a: { state: "unknown", reason: "not_valid" } }, "a"))).toBe("Unknown");
    expect(factText(null)).toBe("—");
    expect(hwReasonText("no_battery")).toBe("this computer has no battery");
    expect(hwReasonText("asleep")).toBe("asleep, not woken");
    expect(hwReasonText("")).toBe("");
  });

  it("formats sizes, capacities, counters and array activity", () => {
    expect(memorySize(16384)).toBe("16 GB");
    expect(memorySize(1536)).toBe("1.5 GB");
    expect(memorySize(512)).toBe("512 MB");
    expect(memorySize(0)).toBe("—");
    expect(capacityText({ state: "read", value: 41040 }, "mWh")).toBe("41,040 mWh");
    expect(capacityText({ state: "unknown", reason: "not_valid" }, "")).toBe("Unknown");
    expect(counterText({ corrected: read(2), uncorrected: { state: "unknown", reason: "not_valid" } })).toBe("2 corrected, Unknown uncorrected");
    expect(arrayActionText({ action: "resync", progress: 8 })).toBe("Resyncing, 8% done");
    expect(arrayActionText({ action: "idle", progress: -1 })).toBe("Idle");
  });

  it("words the battery and hardware error alerts", () => {
    expect(conditionText({ kind: "battery", threshold: 40, minutes: 30 })).toBe("A battery that has lost 40% or more of its design capacity");
    expect(conditionText({ kind: "hardware_errors", threshold: 1, minutes: 30 })).toBe("1 or more uncorrected hardware errors");
    expect(valueText({ kind: "battery", lastValue: 47 })).toBe("47% worn");
    expect(valueText({ kind: "hardware_errors", lastValue: 3 })).toBe("3 errors");
  });
});
