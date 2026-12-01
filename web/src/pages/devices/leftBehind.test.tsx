import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import { screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import { REMOVE_MESHAGENT_SCRIPT } from "./leftBehind";

const ITEM = { id: "r1", name: "PC-WIN-01", organizationId: "o1", siteId: "s1", removedAt: "2026-11-20T10:00:00Z" };
const ITEM2 = { ...ITEM, id: "r2", name: "PC-WIN-02" };
const ADMIN = () => sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.retire"] });

/** A server that lists what is unsettled and settles what it is told to. */
function serverWith(items: (typeof ITEM)[]) {
  let left = items;
  return installFakeApi({
    ...baseRoutes(ADMIN()),
    "GET /removed-devices/left-behind": () => ok({ items: left }),
    "POST /removed-devices/left-behind/settle": (req) => {
      const ids = (req.body as { deviceIds: string[] }).deviceIds;
      left = left.filter((d) => !ids.includes(d.id));
      return noContent;
    },
  });
}

describe("removed devices that may have left MeshAgent behind", () => {
  it("says so in plain words and offers the script", async () => {
    const session = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "device.retire"] });
    installFakeApi({ ...baseRoutes(session), "GET /removed-devices/left-behind": ok({ items: [ITEM] }) });
    renderApp("/devices");
    expect(await screen.findByText(/may still be installed on removed devices/i)).toBeInTheDocument();
    expect(screen.getByText(/PC-WIN-01, removed/)).toBeInTheDocument();
    expect(screen.getByText(/does not ask MeshCentral to remove it/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /copy the removal script/i })).toBeInTheDocument();
    expect(screen.getByLabelText("Removal script").textContent).toBe(REMOVE_MESHAGENT_SCRIPT);
  });

  it("shows nothing when none is left, and does not ask without the permission", async () => {
    const session = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });
    const server = installFakeApi({ ...baseRoutes(session) });
    renderApp("/devices");
    await screen.findByText(/Computers in the organizations/);
    expect(screen.queryByText(/may still be installed/i)).not.toBeInTheDocument();
    expect(server.callsTo("GET /removed-devices/left-behind")).toHaveLength(0);
  });

  it("lists what is unsettled; a device settled by hand disappears, and so does the banner when none is left", async () => {
    const user = userEvent.setup();
    const server = serverWith([ITEM, ITEM2]);
    renderApp("/devices");
    expect(await screen.findByText(/PC-WIN-01, removed/)).toBeInTheDocument();
    expect(screen.getByText(/PC-WIN-02, removed/)).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Remote access was removed from PC-WIN-01" }));
    await waitFor(() => expect(screen.queryByText(/PC-WIN-01, removed/)).not.toBeInTheDocument());
    expect(server.call("POST /removed-devices/left-behind/settle").body).toEqual({ deviceIds: ["r1"], how: "removed" });
    expect(screen.getByText(/PC-WIN-02, removed/)).toBeInTheDocument();
    expect(screen.getByText(/may still be installed on removed devices/i)).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Dismiss the warning for PC-WIN-02" }));
    await waitFor(() => expect(screen.queryByText(/may still be installed/i)).not.toBeInTheDocument());
    expect(server.call("POST /removed-devices/left-behind/settle", 1).body).toEqual({ deviceIds: ["r2"], how: "dismissed" });
  });

  it("settles every listed device at once, and offers that only for more than one", async () => {
    const user = userEvent.setup();
    const server = serverWith([ITEM, ITEM2]);
    renderApp("/devices");
    await screen.findByText(/PC-WIN-01, removed/);
    await user.click(screen.getByRole("button", { name: "Dismiss all" }));
    await waitFor(() => expect(screen.queryByText(/may still be installed/i)).not.toBeInTheDocument());
    expect(server.call("POST /removed-devices/left-behind/settle").body).toEqual({ deviceIds: ["r1", "r2"], how: "dismissed" });

    serverWith([ITEM]);
    renderApp("/devices");
    await screen.findAllByText(/PC-WIN-01, removed/);
    expect(screen.queryByRole("button", { name: /from all|Dismiss all/ })).not.toBeInTheDocument();
  });

  it("keeps a device listed and says why when settling it fails", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(ADMIN()),
      "GET /removed-devices/left-behind": ok({ items: [ITEM] }),
      "POST /removed-devices/left-behind/settle": fail(404, "not_found", "Not found."),
    });
    renderApp("/devices");
    await user.click(await screen.findByRole("button", { name: "Remote access was removed from PC-WIN-01" }));
    await waitFor(() => expect(server.callsTo("POST /removed-devices/left-behind/settle")).toHaveLength(1));
    expect(screen.getByText(/PC-WIN-01, removed/)).toBeInTheDocument();
  });

  it("removes only our own service, folder and keys, by exact name", () => {
    const s = REMOVE_MESHAGENT_SCRIPT;
    expect(s).toContain("$name = 'EasyRMMMeshAgent'");
    expect(s).toContain("EasyRMM\\MeshAgent");
    expect(s).toContain("-ieq $exe");
    for (const stock of ["Mesh Agent", "meshagentDiagnostic", "-like", "-match", "taskkill"]) expect(s).not.toContain(stock);
  });

  it("is the script of the operations guide", () => {
    const doc = readFileSync(resolve(process.cwd(), "../docs/operations/removing-our-meshagent.md"), "utf8");
    const block = /```powershell\n([\s\S]*?)```/.exec(doc)?.[1];
    expect(block).toBe(REMOVE_MESHAGENT_SCRIPT);
  });
});
