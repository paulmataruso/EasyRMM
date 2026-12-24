import { describe, expect, it, vi } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Device } from "../../api/types";
import type { Fit } from "../../lib/useFitsInline";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderWithProviders } from "../../test/render";
import { DeviceActions } from "./DeviceActions";
import { RemoveDeviceButton } from "./deviceRemoval";

// The device header's management actions give up their labels, then gather into one menu, where space is short; Remove
// keeps its own button and is red.

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const DEVICE = device("d1", "FRONT-DESK", { canReconnectRemote: true, canRestartAgent: true, canRemove: true, canRunScripts: true, canSetKind: true, online: true, agent: AGENT });
const LABELS = ["Run script", "Repair", "Restart agent…", "Move to…", "Device kind…"];

function show(fit: Fit, d: Device = DEVICE) {
  installFakeApi({
    ...baseRoutes(sessionView({ permissions: [...sessionView().permissions, "device.edit"] })),
    "GET /devices/d1/repairs": ok({ items: [] }),
    "GET /devices/d1/repair-plan": ok({ summary: "MeshAgent is restarted." }),
  });
  const calls = { onRunScript: vi.fn(), onMove: vi.fn(), onKind: vi.fn() };
  renderWithProviders(<DeviceActions device={d} fit={fit} {...calls} />);
  return calls;
}

async function choose(label: string) {
  await userEvent.click(await screen.findByRole("button", { name: "More actions" }));
  await userEvent.click(within(screen.getByRole("menu", { name: "More actions" })).getByRole("menuitem", { name: label }));
}

describe("the header's management actions", () => {
  it("are labelled buttons in full", async () => {
    show("full");
    for (const name of LABELS) expect(await screen.findByRole("button", { name })).toHaveTextContent(name);
    expect(screen.queryByRole("button", { name: "More actions" })).not.toBeInTheDocument();
  });

  it("are icons named by their labels when compact", async () => {
    show("compact");
    for (const name of LABELS) {
      const button = await screen.findByRole("button", { name });
      expect(button).toHaveAttribute("aria-label", name);
      expect(button).toHaveAttribute("title", name);
      expect(button).toHaveTextContent("");
    }
  });

  it("are the items of one menu when even icons do not fit", async () => {
    show("menu");
    await userEvent.click(await screen.findByRole("button", { name: "More actions" }));
    expect(within(screen.getByRole("menu")).getAllByRole("menuitem").map((i) => i.textContent)).toEqual(LABELS);
    expect(screen.queryByRole("button", { name: "Repair" })).not.toBeInTheDocument();
  });

  it("run the same things from the menu", async () => {
    const calls = show("menu");
    await choose("Run script");
    await choose("Move to…");
    await choose("Device kind…");
    expect([calls.onRunScript, calls.onMove, calls.onKind].map((c) => c.mock.calls.length)).toEqual([1, 1, 1]);
  });

  it.each([
    ["Repair", "Repair FRONT-DESK"],
    ["Restart agent…", "Restart the agent on FRONT-DESK?"],
  ])("open %s's own dialog from the menu", async (label, title) => {
    show("menu");
    await choose(label);
    expect(await screen.findByRole("dialog", { name: title })).toBeInTheDocument();
  });

  it("disable in the menu what cannot run, saying why", async () => {
    show("menu", { ...DEVICE, online: false });
    await userEvent.click(await screen.findByRole("button", { name: "More actions" }));
    const restart = within(screen.getByRole("menu")).getByRole("menuitem", { name: /Restart agent/ });
    expect(restart).toHaveAttribute("aria-disabled", "true");
    expect(restart).toHaveTextContent("The agent must be online.");
    await userEvent.click(restart);
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  });

  it("leave Remove labelled, in the danger style", () => {
    installFakeApi(baseRoutes(sessionView({ isSuperAdmin: true })));
    renderWithProviders(<RemoveDeviceButton device={DEVICE} />);
    const remove = screen.getByRole("button", { name: "Remove" });
    expect(remove).toHaveTextContent("Remove");
    expect(remove).toHaveClass("bg-danger");
  });
});
