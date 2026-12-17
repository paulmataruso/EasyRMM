import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, ok, sessionView, type FakeRequest } from "../../../../../test/fakeApi";
import type { Permission } from "../../../../../api/types";
import { device } from "../../../../../test/fixtures";
import { renderWithProviders } from "../../../../../test/render";
import { HYPERV_SECTIONS } from "../sections";
import { HYPERV_REFUSALS } from "../refusals";
import { AttachImageDialog, DeleteImageDialog, EjectImageDialog } from "./ImageDialogs";
import { FetchImageDialog } from "./FetchImageDialog";
import { ImagesSection } from "./ImagesSection";
import { drivesOf, joinPath, mountedText, nameFromUrl, nameProblem, shortHash, stepText, urlProblem, type IsoList, type IsoRow } from "./images";
import { transferText } from "./useTransfer";

const G1 = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf";
const G2 = "b1ff204a-031a-4097-8b66-7d5b4533771d";
const HOST = device("d1", "EASYRMM-HV", { platform: "windows" });
const HASH = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
const FREE: IsoRow = { name: "win11.iso", path: "D:\\ISO\\win11.iso", sizeBytes: 5 * 2 ** 30, modifiedAt: "2026-12-17T10:00:00Z", sha256: HASH, fetchedAt: "2026-12-17T10:00:00Z", verified: true, mountedOn: [] };
const MOUNTED: IsoRow = { ...FREE, name: "srv.iso", path: "D:\\ISO\\srv.iso", sha256: null, verified: false, mountedOn: [{ vmId: G1, vmName: "web-1", kind: "drive" }] };
const CHECKPOINTED: IsoRow = { ...FREE, name: "old.iso", path: "D:\\ISO\\old.iso", sha256: null, verified: false, mountedOn: [{ vmId: G2, vmName: "db-1", kind: "checkpoint" }] };
const LIST: IsoList = {
  folder: "D:\\ISO",
  items: [FREE, MOUNTED, CHECKPOINTED],
  fetching: [{ opId: "0a5c28d8-9d52-4a3e-9d9a-6f6c59d75a14", path: "D:\\ISO\\new.iso", state: "running", step: "download", percent: 42 }],
  truncated: false,
};
const vmRow = (id: string, name: string, extra: Record<string, unknown> = {}) => ({ id, name, state: "off", generation: 2, clustered: false, incomplete: false, ...extra });

function install(permissions: Permission[] = ["org.view", "site.view", "device.view", "hyperv.view", "hyperv.operate", "hyperv.manage"]) {
  const runs: Record<string, FakeRequest> = {};
  installFakeApi({
    ...baseRoutes(sessionView({ isSuperAdmin: false, permissions })),
    "POST /devices/:id/winmod-read/:action": (req: FakeRequest) => {
      const a = req.params.action!;
      const data =
        a === "hyperv.iso_list"
          ? LIST
          : a === "hyperv.vm_list"
            ? { items: [vmRow(G1, "web-1"), vmRow(G2, "db-1"), vmRow("c1", "clustered", { clustered: true })], next: null, total: 3 }
            : a === "hyperv.status"
              ? { volumes: [{ path: "D:\\", freeBytes: 5e11, sizeBytes: 1e12 }] }
              : {};
      return ok({ action: a, takenAt: "2026-12-17T10:00:00Z", stale: false, data, refreshing: false, offline: false });
    },
    "POST /devices/:id/winmod/:action": (req: FakeRequest) => {
      runs[req.params.action!] = req;
      return ok({ jobId: "j", runId: req.params.action, action: req.params.action, status: "queued", expiresAt: "2026-12-17T11:00:00Z" });
    },
    "GET /winmod/runs/:id": (req: FakeRequest) =>
      ok({ runId: req.params.id, deviceId: "d1", action: req.params.id, version: 1, status: "succeeded", finishedAt: "2026-12-17T10:00:00Z", ok: true, data: { opId: "o", jobId: null, state: "running", revision: 3, epoch: 1, alreadyStarted: false, done: true } }),
  } as Parameters<typeof installFakeApi>[0]);
  return runs;
}

describe("the rules of an image download, as the console checks them first", () => {
  it("refuses an address that is not https, has a user name, another port, a number or an internal name", () => {
    for (const u of ["http://dl.example.org/a.iso", "ftp://dl.example.org/a.iso", "https://u:p@dl.example.org/a.iso", "https://dl.example.org:8443/a.iso", "https://127.0.0.1/a.iso", "https://2130706433/a.iso", "https://[::1]/a.iso", "https://localhost/a.iso", "https://fileserver/a.iso", "https://nas.local/a.iso", "not an address"]) {
      expect(urlProblem(u), u).not.toBe("");
    }
    for (const u of ["https://releases.ubuntu.com/a.iso", "https://dl.example.org:443/a.iso", "https://cafe.be/x.iso", ""]) expect(urlProblem(u), u).toBe("");
  });
  it("names a file, never a partial download, and suggests the name from the address", () => {
    expect(nameProblem("win11.iso")).toBe("");
    expect(nameProblem("a.vhdx")).not.toBe("");
    expect(nameProblem("win.part.iso")).not.toBe("");
    expect(nameProblem("a/b.iso")).not.toBe("");
    expect(nameFromUrl("https://dl.example.org/dir/Win%2011.iso?x=1")).toBe("Win 11.iso");
    expect(nameFromUrl("https://dl.example.org/download")).toBe("");
    expect(joinPath("D:\\ISO\\", "a.iso")).toBe("D:\\ISO\\a.iso");
    expect(joinPath("", "a.iso")).toBe("");
  });
  it("tells a drive from a checkpoint's drive and words a row", () => {
    expect(drivesOf(MOUNTED)).toHaveLength(1);
    expect(drivesOf(CHECKPOINTED)).toHaveLength(0);
    expect(mountedText(CHECKPOINTED)).toBe("db-1 (a checkpoint)");
    expect(mountedText(FREE)).toBe("");
    expect(shortHash(HASH)).toBe("9f86d081884c…");
    expect(stepText("hash")).toMatch(/SHA-256/);
    expect(stepText("nope")).toBe("Working");
  });
  it("has a sentence for every refusal the image scripts print, and adds the reason to an address's", () => {
    for (const c of ["url_refused", "url_unreachable", "iso_size_unknown", "iso_too_large", "iso_hash_mismatch", "job_unknown", "iso_busy", "iso_mounted", "iso_not_ready", "iso_move_open", "vm_operation_open", "drive_occupied"]) {
      expect(HYPERV_REFUSALS[c], c).toBeTruthy();
    }
    expect(transferText({ code: "url_refused", message: "Only https addresses are allowed." })).toBe(`${HYPERV_REFUSALS.url_refused} (Only https addresses are allowed.)`);
    expect(transferText({ code: "iso_hash_mismatch", message: "x" })).toBe(HYPERV_REFUSALS.iso_hash_mismatch);
  });
});

describe("the Images section", () => {
  it("is a section of the tab for who may view", () => {
    const s = HYPERV_SECTIONS.find((x) => x.id === "images");
    expect(s?.permission).toBe("hyperv.view");
  });

  it("shows nothing of a folder until one is chosen", async () => {
    install();
    renderWithProviders(<ImagesSection device={HOST} />);
    expect(await screen.findByText("Choose the folder that holds your DVD images")).toBeInTheDocument();
    expect(await screen.findByRole("button", { name: "Download image" })).toBeDisabled();
  });

  it("lists the images with who has each, the downloads under way and the hash that was checked", async () => {
    install();
    
    renderWithProviders(<ImagesSection device={HOST} />, "/?isoFolder=D%3A%5CISO");
    const row = (await screen.findByText("win11.iso")).closest("tr")!;
    expect(within(row).getByText("Checked")).toBeInTheDocument();
    expect(within(screen.getByText("srv.iso").closest("tr")!).getByText("web-1")).toBeInTheDocument();
    expect(within(screen.getByText("old.iso").closest("tr")!).getByText("db-1 (a checkpoint)")).toBeInTheDocument();
    expect(screen.getByText("D:\\ISO\\new.iso")).toBeInTheDocument();
    expect(screen.getByText("42%")).toBeInTheDocument();
  });

  it("gives who may only view no menu and no download button", async () => {
    install(["org.view", "site.view", "device.view", "hyperv.view"]);
    
    renderWithProviders(<ImagesSection device={HOST} />, "/?isoFolder=D%3A%5CISO");
    await screen.findByText("win11.iso");
    expect(screen.queryByRole("button", { name: "Download image" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Actions for/ })).not.toBeInTheDocument();
  });

  it("offers an image's menu: put in, take out of the machine that has it, and delete only when nothing has it", async () => {
    install();
    
    renderWithProviders(<ImagesSection device={HOST} />, "/?isoFolder=D%3A%5CISO");
    await screen.findByText("win11.iso");
    await userEvent.click(screen.getByRole("button", { name: "Actions for srv.iso" }));
    expect(await screen.findByRole("menuitem", { name: "Put in a machine..." })).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Take out of web-1..." })).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: /Delete\.\.\. \(a machine has it\)/ })).toHaveAttribute("aria-disabled", "true");
  });
});

describe("the dialogs", () => {
  it("downloads with the address, the SHA-256 in lower case, the path and a fresh operation ID, and the path typed to confirm", async () => {
    const runs = install();
    renderWithProviders(<FetchImageDialog device={HOST} folder={"D:\\ISO"} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const go = within(dialog).getByRole("button", { name: "Download" });
    expect(go).toBeDisabled();
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Address" }), "http://dl.example.org/win.iso");
    expect(within(dialog).getByText("Only https addresses are allowed.")).toBeInTheDocument();
    await userEvent.clear(within(dialog).getByRole("textbox", { name: "Address" }));
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Address" }), "https://dl.example.org/win.iso");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "SHA-256" }), HASH.toUpperCase());
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Path to confirm" }), "D:\\ISO\\win.iso");
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.iso_fetch"]).toBeDefined());
    const body = runs["hyperv.iso_fetch"]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.iso_fetch:D:\\ISO\\win.iso");
    expect(body.params).toMatchObject({ url: "https://dl.example.org/win.iso", sha256: HASH, path: "D:\\ISO\\win.iso" });
    expect(body.params.opId).toMatch(/^[0-9a-f-]{36}$/);
  });

  it("will not download with a hash that is not 64 digits", async () => {
    install();
    renderWithProviders(<FetchImageDialog device={HOST} folder={"D:\\ISO"} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "Address" }), "https://dl.example.org/win.iso");
    await userEvent.type(within(dialog).getByRole("textbox", { name: "SHA-256" }), "abc123");
    expect(within(dialog).getByRole("button", { name: "Download" })).toBeDisabled();
    expect(within(dialog).getByText("A SHA-256 is 64 hexadecimal digits.")).toBeInTheDocument();
  });

  it("puts an image in a machine by its ID with the machine's name as the confirmation, and not in a clustered one", async () => {
    const runs = install();
    renderWithProviders(<AttachImageDialog device={HOST} image={FREE} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const pick = within(dialog).getByRole("combobox", { name: "Virtual machine" });
    await waitFor(() => expect(within(pick).getByRole("option", { name: "web-1" })).toBeInTheDocument());
    expect(within(pick).queryByRole("option", { name: "clustered" })).not.toBeInTheDocument();
    const go = within(dialog).getByRole("button", { name: "Put in" });
    expect(go).toBeDisabled();
    await userEvent.selectOptions(pick, G1);
    await userEvent.type(within(dialog).getByRole("textbox"), "web-1");
    await waitFor(() => expect(go).toBeEnabled());
    await userEvent.click(go);
    await waitFor(() => expect(runs["hyperv.iso_attach"]).toBeDefined());
    const body = runs["hyperv.iso_attach"]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.iso_attach:web-1");
    expect(body.params).toMatchObject({ vmId: G1, vmName: "web-1", path: "D:\\ISO\\win11.iso" });
  });

  it("will not put an image in a second machine while another has it", async () => {
    install();
    renderWithProviders(<AttachImageDialog device={HOST} image={MOUNTED} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    const pick = within(dialog).getByRole("combobox", { name: "Virtual machine" });
    await waitFor(() => expect(within(pick).getByRole("option", { name: "db-1" })).toBeInTheDocument());
    await userEvent.selectOptions(pick, G2);
    expect(await within(dialog).findByText(/This image is in a drive of web-1/)).toBeInTheDocument();
    expect(within(dialog).getByRole("button", { name: "Put in" })).toBeDisabled();
  });

  it("takes an image out of a machine with the machine's name as the confirmation", async () => {
    const runs = install();
    renderWithProviders(<EjectImageDialog device={HOST} image={MOUNTED} vm={{ vmId: G1, vmName: "web-1" }} onClose={() => {}} />);
    const dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), "web-1");
    await userEvent.click(within(dialog).getByRole("button", { name: "Eject" }));
    await waitFor(() => expect(runs["hyperv.iso_eject"]).toBeDefined());
    const body = runs["hyperv.iso_eject"]!.body as { params: Record<string, unknown>; confirm: string };
    expect(body.confirm).toBe("hyperv.iso_eject:web-1");
    expect(body.params).toMatchObject({ vmId: G1, vmName: "web-1" });
  });

  it("deletes with the path typed, and not while a machine or a checkpoint has the image", async () => {
    const runs = install();
    const { unmount } = renderWithProviders(<DeleteImageDialog device={HOST} image={CHECKPOINTED} onClose={() => {}} />);
    let dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), CHECKPOINTED.path);
    expect(within(dialog).getByRole("button", { name: "Delete" })).toBeDisabled();
    expect(within(dialog).getByText(/has this image in a drive/)).toBeInTheDocument();
    unmount();
    renderWithProviders(<DeleteImageDialog device={HOST} image={FREE} onClose={() => {}} />);
    dialog = await screen.findByRole("dialog");
    await userEvent.type(within(dialog).getByRole("textbox"), FREE.path);
    await userEvent.click(within(dialog).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(runs["hyperv.iso_delete"]).toBeDefined());
    expect((runs["hyperv.iso_delete"]!.body as { confirm: string }).confirm).toBe("hyperv.iso_delete:D:\\ISO\\win11.iso");
  });
});
