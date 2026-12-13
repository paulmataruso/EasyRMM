import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DeviceEscrow } from "../../api/types";
import {
  baseRoutes,
  installFakeApi,
  ok,
  sessionView,
} from "../../test/fakeApi";
import { device, history, inventory, metrics } from "../../test/fixtures";
import { renderApp } from "../../test/render";

// BitLocker's other actions and the rotation of a key (ADR-0081, amended 2026-12-12): the typed name, then the
// action, then its result. Nothing here shows a key.

const AGENT = {
  version: "1.4.0",
  arch: "amd64",
  sha256: "",
  online: true,
  lastSeenAt: "2026-11-01T10:00:00Z",
  enrolledAt: "2026-10-01T09:00:00Z",
  update: null,
  accepts: null,
  powerShell7: null,
};
const WINDOWS_PC = device("d1", "FRONT-DESK", {
  platform: "windows",
  osDescription: "Windows 11 Pro 24H2",
  agent: AGENT,
});
const windowsOs = { ...inventory().os, name: "Windows 11 Pro", id: "windows" };

const escrow = (over: Partial<DeviceEscrow> = {}): DeviceEscrow => ({
  applicable: true,
  canRead: false,
  twoPerson: false,
  canEnable: true,
  canManage: true,
  keystore: {
    state: "unsealed",
    mode: "tpm",
    recoveryVerified: true,
    fileMode: false,
  },
  volumes: [
    {
      id: "vol-2",
      kind: "bitlocker",
      mount: "D:",
      status: "encrypted",
      method: "XTS-AES 256",
      protection: "off",
      state: "verified",
      protectors: [
        { id: "{AAAA-1}", state: "verified", verifiedAt: "2026-11-01T10:00:00Z" },
      ],
      reportedAt: "2026-11-01T10:00:00Z",
    },
  ],
  ...over,
});

function routes(e: DeviceEscrow, extra: Record<string, unknown> = {}) {
  return {
    ...baseRoutes(
      sessionView({
        isSuperAdmin: false,
        permissions: ["org.view", "site.view", "device.view", "device.bitlocker.manage"] as never,
      }),
    ),
    "GET /devices/:id": ok(WINDOWS_PC),
    "GET /devices/:id/inventory": ok({ inventory: inventory({ os: windowsOs }), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/disks": ok({ items: [] }),
    "GET /devices/:id/escrow": ok(e),
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

const RUN = { jobId: "j1", runId: "r1", action: "bitlocker.resume", status: "queued", expiresAt: "2026-11-01T11:00:00Z" };
const DONE = {
  runId: "r1",
  deviceId: "d1",
  action: "bitlocker.resume",
  version: 1,
  status: "succeeded",
  finishedAt: "2026-11-01T10:05:00Z",
  ok: true,
  data: { volume: "D:", done: "resumed" },
};

async function openDialog() {
  const user = userEvent.setup();
  renderApp("/devices/d1?tab=hardware");
  await user.click(await screen.findByRole("button", { name: "Manage encryption of D:" }));
  const dialog = await screen.findByRole("dialog", { name: "Manage encryption" });
  return { user, dialog };
}

describe("managing a volume's encryption", () => {
  it("shows a suspended volume, and offers Manage only to someone who may", async () => {
    installFakeApi(routes(escrow({ canManage: false })));
    renderApp("/devices/d1?tab=hardware");
    const card = (await screen.findByRole("heading", { name: "Disk recovery keys" })).closest("section") as HTMLElement;
    expect(within(card).getByText("Suspended")).toBeInTheDocument();
    expect(within(card).getByText(/XTS-AES 256/)).toBeInTheDocument();
    expect(within(card).queryByRole("button", { name: /Manage encryption/ })).not.toBeInTheDocument();
  });

  it("offers Resume for a suspended volume and sends the typed confirmation", async () => {
    const server = installFakeApi(
      routes(escrow(), { "POST /devices/:id/winmod/:action": ok(RUN), "GET /winmod/runs/:id": ok(DONE) }),
    );
    const { user, dialog } = await openDialog();
    const options = within(dialog).getAllByRole("option").map((o) => o.textContent);
    expect(options[0]).toBe("Resume protection");
    expect(options).not.toContain("Suspend protection");
    const go = within(dialog).getByRole("button", { name: "Resume protection" });
    expect(go).toBeDisabled();
    await user.type(within(dialog).getByLabelText(/Type the computer’s name to confirm/), "front-desk");
    await user.click(go);
    expect(await screen.findByText("BitLocker protection is on again.")).toBeInTheDocument();
    const call = server.call("POST /devices/:id/winmod/:action");
    expect(call.path).toBe("/devices/d1/winmod/bitlocker.resume");
    expect(call.body).toEqual({ params: { computer: "front-desk", volume: "D:" }, confirm: "bitlocker.resume:front-desk" });
  });

  it("sends the replace mode of the recovery action and the target of a backup", async () => {
    const server = installFakeApi(
      routes(escrow(), { "POST /devices/:id/winmod/:action": ok(RUN), "GET /winmod/runs/:id": ok({ ...DONE, data: { volume: "D:", done: "replaced", escrow: "verified" } }) }),
    );
    const { user, dialog } = await openDialog();
    await user.selectOptions(within(dialog).getByLabelText("Action"), "replace");
    await user.type(within(dialog).getByLabelText(/Type the computer’s name to confirm/), "FRONT-DESK");
    await user.click(within(dialog).getByRole("button", { name: "Replace the recovery password" }));
    await screen.findByText(/The recovery password was replaced/);
    const call = server.call("POST /devices/:id/winmod/:action");
    expect(call.path).toBe("/devices/d1/winmod/bitlocker.recovery");
    expect(call.body).toEqual({ params: { computer: "FRONT-DESK", volume: "D:", mode: "replace" }, confirm: "bitlocker.recovery:FRONT-DESK" });
  });

  it("says in words why the agent refused", async () => {
    installFakeApi(
      routes(escrow(), {
        "POST /devices/:id/winmod/:action": ok(RUN),
        "GET /winmod/runs/:id": ok({ ...DONE, status: "failed", ok: false, failure: { code: "not_joined", message: "x" } }),
      }),
    );
    const { user, dialog } = await openDialog();
    await user.selectOptions(within(dialog).getByLabelText("Action"), "backup_adds");
    await user.type(within(dialog).getByLabelText(/Type the computer’s name to confirm/), "front-desk");
    await user.click(within(dialog).getByRole("button", { name: "Back up to AD DS" }));
    expect(await screen.findByText(/not a member of the directory to back up to/)).toBeInTheDocument();
  });

  it("checks the number of restarts of a suspension", async () => {
    const base = escrow();
    installFakeApi(routes({ ...base, volumes: base.volumes.map((v) => ({ ...v, protection: "on" as const })) }));
    const { user, dialog } = await openDialog();
    expect(within(dialog).getAllByRole("option")[0]).toHaveTextContent("Suspend protection");
    const restarts = within(dialog).getByLabelText(/Restarts to stay suspended/);
    await user.clear(restarts);
    await user.type(restarts, "16");
    await user.type(within(dialog).getByLabelText(/Type the computer’s name to confirm/), "front-desk");
    expect(within(dialog).getByRole("button", { name: "Suspend protection" })).toBeDisabled();
    expect(within(dialog).getByText("Enter a number from 0 to 15.")).toBeInTheDocument();
  });

  it("requests the rotation of a LUKS key and says the agent follows", async () => {
    const luks = escrow({
      volumes: [
        {
          id: "uuid-1",
          kind: "luks",
          mount: "/dev/sda3",
          status: "unlocked",
          state: "verified",
          protectors: [{ id: "tok-1", state: "verified", verifiedAt: "2026-11-01T10:00:00Z" }],
          reportedAt: "2026-11-01T10:00:00Z",
        },
      ],
    });
    const server = installFakeApi(
      routes(luks, { "POST /devices/:id/escrow/rotate": ok({ requested: true }) }),
    );
    const user = userEvent.setup();
    renderApp("/devices/d1?tab=hardware");
    await user.click(await screen.findByRole("button", { name: "Manage encryption of /dev/sda3" }));
    const dialog = await screen.findByRole("dialog", { name: "Manage encryption" });
    await user.type(within(dialog).getByLabelText(/Type the computer’s name to confirm/), "front-desk");
    await user.click(within(dialog).getByRole("button", { name: "Rotate the recovery key" }));
    expect(await screen.findByText(/The rotation was requested/)).toBeInTheDocument();
    expect(server.call("POST /devices/:id/escrow/rotate").body).toEqual({ volume: "uuid-1" });
  });
});
