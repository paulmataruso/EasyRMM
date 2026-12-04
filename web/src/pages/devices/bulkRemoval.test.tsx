import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// ADR-0050: removing several devices from the devices list.

const PC1 = device("d1", "PC-01", { canRemove: true });
const PC2 = device("d2", "PC-02", { canRemove: true });
const PC3 = device("d3", "PC-03", { canRemove: false });
const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.retire"] });

function routes(extra: Record<string, unknown> = {}) {
  return { ...baseRoutes(ADMIN), ...unreportedRoutes(), "GET /devices": ok({ items: [PC1, PC2, PC3] }), "GET /removed-devices/left-behind": ok({ items: [] }), "GET /devices/:id": ok(PC1), ...extra } as Parameters<
    typeof installFakeApi
  >[0];
}

describe("removing several devices", () => {
  it("offers the button only for chosen devices the person may remove, and leaves the others out", async () => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp("/devices");
    await screen.findByText("PC-01");
    expect(screen.queryByRole("button", { name: /^Remove \d/ })).not.toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: "Choose PC-03" }));
    expect(screen.queryByRole("button", { name: /^Remove \d/ })).not.toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: "Choose PC-01" }));
    await user.click(screen.getByRole("button", { name: "Remove 1 device…" }));
    const dialog = await screen.findByRole("dialog", { name: "Remove 1 device?" });
    expect(within(dialog).getByText(/1 chosen device you may not remove is left out/)).toBeInTheDocument();
    expect(within(dialog).queryByText("PC-03")).not.toBeInTheDocument();
  });

  it("asks for the count typed, sends the devices, and says which could not be removed", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(
      routes({
        "POST /devices/bulk-removal": ok({
          asked: 1,
          removed: 0,
          failed: 1,
          results: [
            { id: "d1", name: "PC-01", ok: true, status: "asked" },
            { id: "d2", name: "PC-02", ok: false, code: "conflict", message: "The server cannot sign instructions to agents." },
          ],
        }),
      }),
    );
    renderApp("/devices");
    await screen.findByText("PC-01");
    await user.click(screen.getByRole("checkbox", { name: "Choose every device in the list" }));
    await user.click(screen.getByRole("button", { name: "Remove 2 devices…" }));
    const dialog = await screen.findByRole("dialog", { name: "Remove 2 devices?" });
    const go = within(dialog).getByRole("button", { name: "Remove devices" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/Type remove 2 to confirm/), "remove 2");
    expect(go).toBeEnabled();
    await user.click(go);
    await waitFor(() => expect(server.callsTo("POST /devices/bulk-removal")).toHaveLength(1));
    expect(server.call("POST /devices/bulk-removal").body).toEqual({ deviceIds: ["d1", "d2"], force: false });
    expect(await within(dialog).findByText("1 device not removed")).toBeInTheDocument();
    expect(within(dialog).getByText(/PC-02: The server cannot sign instructions to agents\./)).toBeInTheDocument();
  });

  it("removes at once when asked not to wait", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ "POST /devices/bulk-removal": ok({ asked: 0, removed: 1, failed: 0, results: [{ id: "d1", name: "PC-01", ok: true, status: "removed" }] }) }));
    renderApp("/devices");
    await screen.findByText("PC-01");
    await user.click(screen.getByRole("checkbox", { name: "Choose PC-01" }));
    await user.click(screen.getByRole("button", { name: "Remove 1 device…" }));
    const dialog = await screen.findByRole("dialog", { name: "Remove 1 device?" });
    await user.click(within(dialog).getByRole("checkbox", { name: /without waiting for their agents/ }));
    await user.type(within(dialog).getByLabelText(/Type remove 1 to confirm/), "remove 1");
    await user.click(within(dialog).getByRole("button", { name: "Remove now" }));
    await waitFor(() => expect(server.call("POST /devices/bulk-removal").body).toEqual({ deviceIds: ["d1"], force: true }));
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });
});
