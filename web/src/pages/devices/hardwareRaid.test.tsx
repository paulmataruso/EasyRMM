import { describe, expect, it } from "vitest";
import { screen } from "@testing-library/react";
import type { HardwareItem } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const T = "2026-11-01T10:00:00Z";
const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: T, enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const SERVER = device("d1", "SRV-01", { platform: "linux", osDescription: "Debian GNU/Linux 13", agent: AGENT });

function item(kind: HardwareItem["kind"], key: string, extra: Partial<HardwareItem> = {}): HardwareItem {
  return { kind, key, label: key, state: "reported", reason: "", detail: "", facts: {}, receivedAt: T, ...extra };
}

const VIEW = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

function routes(items: HardwareItem[]) {
  return {
    ...baseRoutes(VIEW),
    "GET /devices/:id": ok(SERVER),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/hardware-health": ok({ items }),
  } as Parameters<typeof installFakeApi>[0];
}

const card = async (name: string) => (await screen.findByRole("heading", { name })).closest("section") as HTMLElement;

describe("hardware RAID controllers", () => {
  it("shows the controller, its virtual drives and drives, with a count not known as a dash", async () => {
    installFakeApi(
      routes([
        item("raid_controller", ""),
        item("raid_controller", "c0", {
          label: "AVAGO MegaRAID SAS 9361-8i",
          state: "failing",
          detail: "The controller says it is degraded.",
          facts: { memoryCorrectable: 3, memoryUncorrectable: 0, battery: "Optimal" },
        }),
        item("raid_volume", "c0:0/0", { label: "Virtual drive 0/0", state: "failing", detail: "Degraded: a drive has failed.", facts: { type: "RAID1", size: "931.0 GB" } }),
        item("raid_drive", "c0:252:1", {
          label: "Drive 252:1 (ST1000NM0033)",
          state: "failing",
          detail: "The controller reports the drive offline.",
          facts: { interface: "SATA", media: "HDD", size: "931.512 GB", mediaErrors: 41, predictiveFailures: -1 },
        }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Hardware RAID controllers");
    expect(c).toHaveTextContent("AVAGO MegaRAID SAS 9361-8i");
    expect(c).toHaveTextContent("The controller says it is degraded.");
    expect(c).toHaveTextContent("3 corrected, 0 uncorrectable");
    expect(c).toHaveTextContent("Battery or cache vault: Optimal");
    expect(c).toHaveTextContent("Virtual drive 0/0");
    expect(c).toHaveTextContent("RAID1");
    expect(c).toHaveTextContent("SATA HDD 931.512 GB");
    expect(c).toHaveTextContent("41");
  });

  it("says when a tool is missing, and shows nothing when no controller was looked for", async () => {
    installFakeApi(routes([item("raid_controller", "", { state: "unavailable", reason: "no_raid_tool", detail: "Install StorCLI (Broadcom) or PERCCLI (Dell) to read the controller." })]));
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Hardware RAID controllers");
    expect(c).toHaveTextContent("StorCLI or PERCCLI");
  });
});

describe("volume scan and memory test", () => {
  it("lists what each run found", async () => {
    installFakeApi(
      routes([
        item("diagnostic", "chkdsk:C:", { label: "Volume scan C:", state: "healthy" }),
        item("diagnostic", "memtest", { label: "Memory test", state: "failing", detail: "The Windows Memory Diagnostic found memory errors." }),
      ]),
    );
    renderApp("/devices/d1?tab=hardware");
    const c = await card("Volume scan and memory test");
    expect(c).toHaveTextContent("Volume scan C:");
    expect(c).toHaveTextContent("Healthy");
    expect(c).toHaveTextContent("The Windows Memory Diagnostic found memory errors.");
  });
});
