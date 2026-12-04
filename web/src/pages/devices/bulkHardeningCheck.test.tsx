import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, job } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { hardeningCheckParts } from "./BulkHardeningCheckDialog";

// A hardening check on devices of both platforms is sent as one job per platform (ADR-0051).

const AGENT = { version: "1.5.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-12-03T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const WIN = device("w1", "PC-12", { platform: "windows", agent: AGENT });
const WIN2 = device("w2", "PC-13", { platform: "windows", agent: AGENT });
const LIN = device("l1", "DB-01", { platform: "linux", agent: AGENT });
const MAC = device("m1", "MAC-1", { platform: "macos", agent: AGENT });
const BARE = device("w3", "PC-14", { platform: "windows", agent: null });
const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "script.run", "job.view"] });

describe("the platforms of a hardening check", () => {
  it("splits devices into one part per platform and leaves out what hardening does not cover", () => {
    const { parts, left } = hardeningCheckParts([WIN, LIN, WIN2, MAC, BARE]);
    expect(parts.map((p) => [p.platform, p.devices.map((d) => d.id)])).toEqual([["linux", ["l1"]], ["windows", ["w1", "w2"]]]);
    expect(left.map((d) => d.id)).toEqual(["m1", "w3"]);
  });
});

describe("the devices list", () => {
  it("checks a Windows and a Linux device with one job each", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(TECH),
      ...unreportedRoutes(),
      "GET /devices": ok({ items: [WIN, LIN] }),
      "POST /jobs/hardening": () => ({ status: 201, body: job("j9", "Check hardening", { kind: "hardening" }) }),
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices");
    const table = await screen.findByRole("table");
    await user.click(within(table).getByRole("checkbox", { name: "Choose every device in the list" }));
    await user.click(screen.getByRole("button", { name: "Check hardening on 2 devices" }));
    const dialog = await screen.findByRole("dialog", { name: "Check hardening on 2 devices" });
    expect(within(dialog).getByText("1 Linux computer")).toBeInTheDocument();
    expect(within(dialog).getByText("1 Windows computer")).toBeInTheDocument();
    await user.click(within(dialog).getByRole("button", { name: "Run 2 checks" }));
    await waitFor(() => expect(server.callsTo("POST /jobs/hardening")).toHaveLength(2));
    const bodies = server.callsTo("POST /jobs/hardening").map((c) => c.body as { deviceIds: string[]; platform?: string; mode: string });
    expect(bodies.map((b) => [b.platform ?? "linux", b.deviceIds, b.mode])).toEqual([["linux", ["l1"], "check"], ["windows", ["w1"], "check"]]);
  });
});
