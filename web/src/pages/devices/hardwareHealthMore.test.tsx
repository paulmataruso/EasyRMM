import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { HardwareItem } from "../../api/types";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics, org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { deviceHardwareHealth } from "./diskHealthText";
import { metricUnit, supplySourceText, supplyStatusText, trendText } from "./hardwareHealthText";

const T = "2026-11-01T10:00:00Z";
const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: T, enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const SERVER = device("d1", "SRV-01", { platform: "linux", osDescription: "Debian GNU/Linux 13", agent: AGENT });

function item(kind: HardwareItem["kind"], key: string, extra: Partial<HardwareItem> = {}): HardwareItem {
  return { kind, key, label: key, state: "reported", reason: "", detail: "", facts: {}, receivedAt: T, ...extra };
}
const read = (value: number) => ({ state: "read", value });

const VIEW = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });
const EDIT = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.edit"] });

function routes(items: HardwareItem[], session = VIEW) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(SERVER),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/hardware-health": ok({ items }),
  } as Parameters<typeof installFakeApi>[0];
}

const card = async (name: string) => (await screen.findByRole("heading", { name })).closest("section") as HTMLElement;

describe("power supplies and the management controller", () => {
  it("shows each supply with its state, where its status comes from, and the controller", async () => {
    installFakeApi(
      routes([
        item("psu", ""),
        item("psu", "smbios:PSU 1", { label: "PSU 1", state: "healthy", facts: { source: "smbios", manufacturer: "Delta", model: "DPS-750", maxWatts: 750, status: "ok", unplugged: false } }),
        item("psu", "ipmi:PS2 Status", {
          label: "PS2 Status",
          state: "failing",
          detail: "The power supply reports: input lost.",
          facts: { source: "ipmi", status: "critical", unplugged: true, maxWatts: 0 },
        }),
        item("controller", "", { facts: { ipmi: true, firmware: "2.10", vendor: "Dell", redfishHostInterface: true } }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Power supplies and management controller");
    expect(c).toHaveTextContent("PSU 1");
    expect(c).toHaveTextContent("Delta DPS-750");
    expect(c).toHaveTextContent("750 W");
    expect(c).toHaveTextContent("Firmware (SMBIOS), as the firmware last set it");
    expect(c).toHaveTextContent("The power supply reports: input lost.");
    expect(c).toHaveTextContent("Critical");
    expect(c).toHaveTextContent("Management controller, read now");
    expect(c).toHaveTextContent("Dell");
    expect(c).toHaveTextContent("2.10");
    expect(c).toHaveTextContent("needs credentials EasyRMM does not have");
  });

  it("says why a virtual machine or a computer with no controller shows none, never healthy", async () => {
    installFakeApi(
      routes([
        item("psu", "", { state: "unsupported", reason: "virtual_machine" }),
        item("controller", "", { state: "unavailable", reason: "no_ipmi" }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Power supplies and management controller");
    expect(c).toHaveTextContent("Unsupported: a virtual machine has no hardware of its own to read");
    expect(c).toHaveTextContent("Unavailable: no IPMI device");
    expect(c).not.toHaveTextContent("Healthy");
  });
});

describe("history", () => {
  it("shows a battery's wear over 30 days from the history route", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes([
        item("battery", ""),
        item("battery", "BAT0", { label: "BAT0", state: "healthy", facts: { unit: "mWh", status: "idle", wear: 12, designCapacity: read(57000), fullCapacity: read(50160) } }),
      ]),
      "GET /devices/:id/hardware-health/history": ok({
        kind: "battery",
        key: "BAT0",
        days: 30,
        change: 9,
        points: [
          { at: "2026-10-05T10:00:00Z", state: "healthy", metric: 3 },
          { at: "2026-10-20T10:00:00Z", state: "healthy", metric: 8 },
          { at: "2026-11-01T10:00:00Z", state: "healthy", metric: 12 },
        ],
      }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Batteries");
    await user.click(within(c).getByRole("button", { name: "Show the history of BAT0" }));
    expect(await within(c).findByText("Wear rose 9 points in 30 days.")).toBeInTheDocument();
    const q = server.call("GET /devices/:id/hardware-health/history").query;
    expect([q.get("kind"), q.get("key"), q.get("days")]).toEqual(["battery", "BAT0", "30"]);
    await user.click(within(c).getByRole("button", { name: "Hide the history of BAT0" }));
    expect(within(c).queryByText(/Wear rose/)).not.toBeInTheDocument();
  });

  it("offers history for a temperature and for a controller's errors, not for a fan or a DIMM", async () => {
    installFakeApi({
      ...routes([
        item("sensor", ""),
        item("sensor", "temperature:ipmi/Inlet", { label: "Inlet", state: "healthy", facts: { sensor: "temperature", chip: "ipmi", value: read(30) } }),
        item("sensor", "fan:ipmi/Fan1", { label: "Fan1", state: "reported", facts: { sensor: "fan", chip: "ipmi", value: read(1200) } }),
        item("memory_errors", ""),
        item("memory_errors", "mc0", { label: "", state: "healthy", facts: { corrected: read(0), uncorrected: read(0) } }),
        item("memory_errors", "mc0/dimm0", { label: "A1", state: "healthy", facts: { corrected: read(0), uncorrected: read(0) } }),
      ]),
      "GET /devices/:id/hardware-health/history": ok({ kind: "sensor", key: "x", days: 30, change: 0, points: [] }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1?tab=hardware");
    const s = await card("Temperatures and fans");
    expect(within(s).getAllByRole("button", { name: /history of/ })).toHaveLength(1);
    expect(within(s).getByRole("button", { name: "Show the history of Inlet" })).toBeInTheDocument();
    const e = await card("Hardware errors");
    expect(within(e).getAllByRole("button", { name: /history of/ })).toHaveLength(1);
    expect(within(e).getByRole("button", { name: "Show the history of mc0" })).toBeInTheDocument();
  });
});

describe("read now", () => {
  it("asks for a reading, and says when the server wants a wait", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes([item("battery", "")], EDIT),
      "POST /devices/:id/hardware-health/read": noContent,
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1?tab=hardware");
    await card("Batteries");
    await user.click(await screen.findByRole("button", { name: "Read now" }));
    await waitFor(() => expect(server.callsTo("POST /devices/:id/hardware-health/read")).toHaveLength(1));
    expect(await screen.findByText(/The agent reads at its next check-in/)).toBeInTheDocument();
    server.on("POST /devices/:id/hardware-health/read", fail(429, "read_now_too_soon", "A reading was asked for less than 5 minutes ago. Try again later."));
    await user.click(screen.getByRole("button", { name: "Read now" }));
    expect(await screen.findByText(/A reading was asked for less than 5 minutes ago/)).toBeInTheDocument();
  });

  it("is not offered to someone who may only view the device", async () => {
    installFakeApi(routes([item("battery", "")]));
    renderApp("/devices/d1?tab=hardware");
    await card("Batteries");
    expect(screen.queryByRole("button", { name: "Read now" })).not.toBeInTheDocument();
  });
});

describe("hardware health across the fleet", () => {
  const LINUX = { platform: "linux" as const, agent: AGENT };
  const DEVICES = [
    device("d1", "DB-01", { ...LINUX, hardwareHealth: { label: "failing", states: { failing: 1, healthy: 2, unsupported: 1 } } }),
    device("d2", "WEB-01", { ...LINUX, hardwareHealth: { label: "healthy", states: { healthy: 3, unavailable: 2 } } }),
    device("d3", "BUILD-01", { ...LINUX }),
  ];
  const matches: Record<string, string[]> = { failing: ["d1"], healthy: ["d2"], unavailable: ["d2"], unsupported: ["d1"], not_reported: ["d3"] };
  const lists = {
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
  };

  it("labels each device, and filters on the server", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(VIEW),
      ...lists,
      "GET /devices": (r) => {
        const f = r.query.get("hardwareHealth");
        return ok({ items: DEVICES.filter((d) => !f || matches[f]?.includes(d.id)) });
      },
    });
    renderApp("/devices");
    await screen.findByRole("link", { name: "DB-01" });
    expect(screen.getByRole("columnheader", { name: "Hardware" })).toBeInTheDocument();
    const row = (name: string) => within(screen.getByRole("row", { name: new RegExp(name) }));
    expect(row("DB-01").getByText("Failing, 1 item unsupported")).toHaveAttribute("title", "1 item failing, 2 items healthy, 1 item unsupported");
    expect(row("WEB-01").getByText("Healthy, 2 items unavailable")).toBeInTheDocument();
    expect(row("BUILD-01").getByTitle("The device's agent has reported no hardware health beyond its disks.")).toHaveTextContent("Not reported");

    await user.selectOptions(screen.getByLabelText("Hardware health"), "failing");
    await waitFor(() => expect(server.callsTo("GET /devices").at(-1)?.query.get("hardwareHealth")).toBe("failing"));
    await waitFor(() => expect(screen.queryByRole("link", { name: "WEB-01" })).not.toBeInTheDocument());
    expect(screen.getByRole("link", { name: "DB-01" })).toBeInTheDocument();
  });

  it("has no column while no device in the list has reported hardware health", async () => {
    installFakeApi({ ...baseRoutes(VIEW), ...lists, "GET /devices": ok({ items: [DEVICES[2]] }) });
    renderApp("/devices");
    await screen.findByRole("link", { name: "BUILD-01" });
    expect(screen.queryByRole("columnheader", { name: "Hardware" })).not.toBeInTheDocument();
  });
});

describe("the words of history and power", () => {
  it("says what a history did", () => {
    expect(trendText("battery", [{ metric: 3 }, { metric: 12 }], 9, 30)).toBe("Wear rose 9 points in 30 days.");
    expect(trendText("battery", [{ metric: 5 }, { metric: 4 }], -1, 1)).toBe("Wear fell 1 point in 1 day.");
    expect(trendText("memory_errors", [{ metric: 0 }, { metric: 0 }], 0, 30)).toBe("The count did not change in 30 days.");
    expect(trendText("memory_errors", [{ metric: 0 }, { metric: 2 }], 2, 30)).toBe("The count rose 2 in 30 days.");
    expect(trendText("sensor", [{ metric: 40.2 }, { metric: 71 }, { metric: 55 }], 15, 30)).toBe("Between 40 and 71 °C in 30 days.");
    expect(trendText("battery", [{ metric: 3 }], 0, 30)).toBe("Not enough readings yet to show a trend.");
  });

  it("gives units, statuses and sources", () => {
    expect(metricUnit({ kind: "battery", facts: {} })).toBe("%");
    expect(metricUnit({ kind: "sensor", facts: { sensor: "fan" } })).toBe(" RPM");
    expect(metricUnit({ kind: "sensor", facts: { sensor: "temperature" } })).toBe(" °C");
    expect(metricUnit({ kind: "whea", facts: {} })).toBe("");
    expect(supplyStatusText("non_critical")).toBe("Non-critical");
    expect(supplyStatusText("odd")).toBe("Unknown");
    expect(supplySourceText("ipmi")).toMatch(/read now/);
    expect(supplySourceText("smbios")).toMatch(/SMBIOS/);
  });

  it("labels a device's other hardware as the disks are, in items", () => {
    expect(deviceHardwareHealth(null)).toMatchObject({ label: "Not reported", rank: 7 });
    expect(deviceHardwareHealth({ label: "unavailable", states: { unavailable: 4 } }).label).toBe("Unavailable, 4 items");
    expect(deviceHardwareHealth({ label: "warning", states: { warning: 1, healthy: 1 } }).title).toBe("1 item warning, 1 item healthy");
  });
});
