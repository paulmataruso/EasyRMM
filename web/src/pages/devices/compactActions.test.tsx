import { describe, expect, it, vi } from "vitest";
import { fireEvent, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import type { Device } from "../../api/types";
import type { Fit } from "../../lib/useFitsInline";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderWithProviders } from "../../test/render";
import { DeviceActions } from "./DeviceActions";

// Where space is short the device header's management actions give up their labels, then gather into one menu, which
// Remove joins last; Remove is red wherever it is.

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const DEVICE = device("d1", "FRONT-DESK", { canReconnectRemote: true, canRestartAgent: true, canRemove: true, canRunScripts: true, canSetKind: true, online: true, agent: AGENT });
const LABELS = ["Run script", "Repair", "Restart agent…", "Move to…", "Device kind…"];

function api() {
  installFakeApi({
    ...baseRoutes(sessionView({ permissions: [...sessionView().permissions, "device.edit"] })),
    "GET /devices/d1/repairs": ok({ items: [] }),
    "GET /devices/d1/repair-plan": ok({ summary: "MeshAgent is restarted." }),
    "GET /devices": ok({ items: [] }),
  });
}

function show(fit: Fit, d: Device = DEVICE) {
  api();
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

  it.each(["full", "compact", "menu"] as const)("leave Remove labelled, in the danger style (%s)", async (fit) => {
    show(fit);
    const remove = await screen.findByRole("button", { name: "Remove" });
    expect(remove).toHaveTextContent("Remove");
    expect(remove).toHaveClass("bg-danger");
  });

  it.each(["menuAll", "icons"] as const)("hold Remove last in the menu, red, below a line (%s)", async (fit) => {
    show(fit);
    await userEvent.click(await screen.findByRole("button", { name: "More actions" }));
    const menu = screen.getByRole("menu", { name: "More actions" });
    const items = within(menu).getAllByRole("menuitem");
    expect(items.map((i) => i.textContent)).toEqual([...LABELS, "Remove"]);
    expect(items.at(-1)).toHaveClass("text-danger!");
    expect(within(menu).getByRole("separator").nextElementSibling).toBe(items.at(-1));
    expect(screen.queryByRole("button", { name: "Remove" })).not.toBeInTheDocument();
    await userEvent.click(items.at(-1)!);
    expect(await screen.findByRole("dialog", { name: "Remove FRONT-DESK?" })).toBeInTheDocument();
  });

  it("do not offer Remove in the menu to those who may not remove", async () => {
    show("icons", { ...DEVICE, canRemove: false });
    await userEvent.click(await screen.findByRole("button", { name: "More actions" }));
    expect(screen.queryByRole("menuitem", { name: "Remove" })).not.toBeInTheDocument();
  });

  it("keep Remove's dialog open when the form changes under it", async () => {
    api();
    function Resized() {
      const [fit, setFit] = useState<Fit>("icons");
      return (
        <>
          <button onClick={() => setFit("full")}>widen</button>
          <DeviceActions device={DEVICE} fit={fit} onRunScript={vi.fn()} onMove={vi.fn()} onKind={vi.fn()} />
        </>
      );
    }
    renderWithProviders(<Resized />);
    await choose("Remove");
    fireEvent.click(screen.getByText("widen"));
    expect(screen.getByRole("button", { name: "Run script" })).toBeInTheDocument();
    expect(screen.getByRole("dialog", { name: "Remove FRONT-DESK?" })).toBeInTheDocument();
  });
});
