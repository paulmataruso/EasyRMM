import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import type { EncryptionEvent, FleetReport } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// The Encryption tab (ADR-0081, amended 2026-12-12): the fleet report and its history.

const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

const report: FleetReport = {
  summary: { volumes: 3, encrypted: 2, suspended: 1, notEscrowed: 1, rotationDue: 0, notEncrypted: 1 },
  volumes: [
    {
      deviceId: "d1", deviceName: "FRONT-DESK", organizationId: "o1", siteId: "s1", volumeId: "v1", kind: "bitlocker", mount: "C:",
      status: "encrypted", method: "XTS-AES 256", protection: "off", protectors: ["recovery_password", "tpm"], escrow: "escrowed",
      lastRotation: "2026-12-01T10:00:00Z", rotationDue: false, reportedAt: "2026-12-10T10:00:00Z",
    },
    {
      deviceId: "d2", deviceName: "plant-srv", organizationId: "o1", siteId: "s1", volumeId: "v2", kind: "luks", mount: "/dev/sda3",
      status: "unlocked", protectors: ["tok-1"], escrow: "not_escrowed", rotationDue: false, reportedAt: "2026-12-10T10:00:00Z",
    },
    {
      deviceId: "d3", deviceName: "lab-pc", organizationId: "o1", siteId: "s1", volumeId: "v3", kind: "bitlocker", mount: "C:",
      status: "decrypted", protection: "off", protectors: [], escrow: "not_applicable", escrowReason: "BitLocker is not on this volume.", rotationDue: false, reportedAt: "2026-12-10T10:00:00Z",
    },
  ],
};
const events: EncryptionEvent[] = [
  { id: "e1", deviceId: "d1", deviceName: "FRONT-DESK", volumeId: "v1", kind: "bitlocker", mount: "C:", event: "changed", detail: "protection on to off", occurredAt: "2026-12-10T10:00:00Z" },
  { id: "e2", deviceId: "d1", deviceName: "FRONT-DESK", volumeId: "v1", kind: "bitlocker", mount: "C:", event: "rotated", detail: "", occurredAt: "2026-12-01T10:00:00Z" },
];

function routes(r: FleetReport, ev: EncryptionEvent[]) {
  return {
    ...baseRoutes(VIEWER),
    ...unreportedRoutes(),
    "GET /patching/scope": ok({ organizationId: "o1", organizationName: "Northwind Traders", siteId: null, siteName: "", devices: 0, byPlatform: [], skipped: [], canManage: false }),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id/sites": ok({ items: [site("s1", "o1", "Head office")] }),
    "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
    "GET /sites/:id": ok(site("s1", "o1", "Head office")),
    "GET /patching": ok({ configured: false }),
    "GET /audit": ok({ items: [] }),
    "GET /encryption/report": ok(r),
    "GET /encryption/history": ok({ events: ev }),
  } as Parameters<typeof installFakeApi>[0];
}

describe("the Encryption tab", () => {
  it("lists every volume with its state, method, protectors, escrow and last rotation", async () => {
    const server = installFakeApi(routes(report, events));
    renderApp("/sites/s1?tab=encryption");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByRole("link", { name: "FRONT-DESK" })).toHaveAttribute("href", "/devices/d1");
    expect(main.getByText("XTS-AES 256")).toBeInTheDocument();
    expect(main.getByText("recovery_password, tpm")).toBeInTheDocument();
    expect(main.getByText("Suspended")).toBeInTheDocument();
    expect(main.getByText("Escrowed")).toBeInTheDocument();
    expect(main.getByText("Not escrowed")).toBeInTheDocument();
    expect(main.getByText("Not applicable")).toBeInTheDocument();
    expect(main.getByText("1 without an escrowed key")).toBeInTheDocument();
    expect(main.getAllByText("Never")).toHaveLength(2);
    // The tab of a site narrows the report to the site.
    expect(server.callsTo("GET /encryption/report")[0]?.query.get("siteId")).toBe("s1");
  });

  it("lists the history, newest first", async () => {
    installFakeApi(routes(report, events));
    renderApp("/organizations/o1?tab=encryption");
    const main = within(await screen.findByRole("main"));
    expect(await main.findByText("protection on to off")).toBeInTheDocument();
    expect(main.getByText("Recovery key rotated")).toBeInTheDocument();
  });

  it("says so when nothing is reported", async () => {
    installFakeApi(routes({ summary: { volumes: 0, encrypted: 0, suspended: 0, notEscrowed: 0, rotationDue: 0, notEncrypted: 0 }, volumes: [] }, []));
    renderApp("/organizations/o1?tab=encryption");
    expect(await screen.findByText("No volumes reported")).toBeInTheDocument();
    expect(screen.getByText("Nothing has changed yet")).toBeInTheDocument();
  });
});
