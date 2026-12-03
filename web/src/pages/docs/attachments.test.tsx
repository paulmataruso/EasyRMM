import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Attachment, StorageUsage } from "../../api/attachmentTypes";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { org, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const DOC = ["org.view", "org.manage", "site.view", "site.manage", "doc.view", "doc.manage"] as const;
const NORTHWIND = org("o1", "Northwind Traders", { canManageDocumentation: true });
const HQ = site("s1", "o1", "Head office", { canManageDocumentation: true });

const file = (id: string, name: string, extra: Partial<Attachment> = {}): Attachment => ({
  id,
  organizationId: "o1",
  siteId: null,
  assetId: null,
  subject: "organization",
  name,
  contentType: "application/pdf",
  size: 2048,
  hasThumbnail: false,
  previewable: false,
  replacesId: null,
  superseded: false,
  uploadedBy: "ada@example.com",
  uploadedAt: "2026-12-01T10:00:00Z",
  canManage: true,
  ...extra,
});

const USAGE: StorageUsage = { usedBytes: 512 * 1024 ** 2, quotaBytes: 1024 ** 3 };

const routes = (permissions: readonly string[] = DOC, items: Attachment[] = [file("a1", "contract.pdf")]) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...permissions] as never })),
  "GET /organizations/:id": ok(NORTHWIND),
  "GET /organizations/:id/sites": ok({ items: [HQ] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /organizations/:id/documentation/usage": ok(USAGE),
  "GET /attachments": ok({ items }),
  "GET /audit": ok({ items: [] }),
});

describe("files kept with an organization", () => {
  it("lists them with a download that is a plain download, and the storage used", async () => {
    installFakeApi(
      routes(DOC, [
        file("a1", "contract.pdf"),
        file("a2", "rack.png", { contentType: "image/png", previewable: true, hasThumbnail: true, siteId: "s1", subject: "site" }),
        file("a0", "plan v1.vsdx", { superseded: true }),
      ]),
    );
    renderApp("/organizations/o1?tab=files");
    const list = await screen.findByRole("list", { name: "Files" });
    expect(within(list).getAllByRole("listitem")).toHaveLength(3);
    expect(within(list).getByRole("link", { name: "Download contract.pdf" })).toHaveAttribute("href", "/api/v1/attachments/a1/content");
    expect(within(list).getByRole("link", { name: "Download contract.pdf" })).toHaveAttribute("download");
    expect(within(list).getByText("Older version")).toBeInTheDocument();
    // Only a picture can be viewed, and from its own preview address.
    expect(within(list).getAllByRole("button", { name: /^View / })).toHaveLength(1);
    const thumb = list.querySelector("img");
    expect(thumb).toHaveAttribute("src", "/api/v1/attachments/a2/thumbnail");
    const storage = (await screen.findByRole("heading", { name: "Storage" })).closest("section")!;
    expect(within(storage).getByRole("progressbar", { name: "This organization" })).toHaveAttribute("aria-valuenow", "50");
    expect(within(storage).queryByRole("button", { name: "Change limits" })).not.toBeInTheDocument();
  });

  it("uploads a file with its name percent-encoded, and a new version of one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /attachments": (r) => ok(file("a9", decodeURIComponent(r.headers["x-file-name"] ?? ""))),
    });
    renderApp("/organizations/o1?tab=files");
    await screen.findByRole("list", { name: "Files" });
    const chooser = screen.getByLabelText("Choose a file to upload");
    await user.upload(chooser, new File(["hello"], "Café plan.txt", { type: "text/plain" }));
    expect(await screen.findByText("Café plan.txt was added.")).toBeInTheDocument();
    let call = server.call("POST /attachments");
    expect(call.query.get("subject")).toBe("organization:o1");
    expect(call.query.get("replaces")).toBeNull();
    expect(call.headers["x-file-name"]).toBe("Caf%C3%A9%20plan.txt");

    await user.click(screen.getByRole("button", { name: "Upload a new version of contract.pdf" }));
    await user.upload(chooser, new File(["%PDF-1"], "contract.pdf"));
    await waitFor(() => expect(server.callsTo("POST /attachments")).toHaveLength(2));
    call = server.call("POST /attachments", 1);
    expect(call.query.get("replaces")).toBe("a1");
  });

  it("refuses a file over 25 MiB without sending it, and shows the server's refusal", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "POST /attachments": fail(409, "quota_exceeded", "This organization's documentation storage is full."),
    });
    renderApp("/organizations/o1?tab=files");
    await screen.findByRole("list", { name: "Files" });
    const chooser = screen.getByLabelText("Choose a file to upload");
    const big = new File(["x"], "big.log");
    Object.defineProperty(big, "size", { value: 26 * 1024 * 1024 });
    await user.upload(chooser, big);
    expect(await screen.findByRole("alert")).toHaveTextContent("big.log is 26 MiB. Files can be at most 25 MiB.");
    expect(server.callsTo("POST /attachments")).toHaveLength(0);
    await user.upload(chooser, new File(["x"], "small.log"));
    expect(await screen.findByText("This organization's documentation storage is full.")).toBeInTheDocument();
  });

  it("moves a file to the trash and restores it from there", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "DELETE /attachments/:id": noContent,
      "POST /attachments/:id/restore": noContent,
    });
    renderApp("/organizations/o1?tab=files");
    await screen.findByRole("list", { name: "Files" });
    await user.click(screen.getByRole("button", { name: "Delete contract.pdf" }));
    const confirm = await screen.findByRole("dialog", { name: "Delete file" });
    await user.click(within(confirm).getByRole("button", { name: "Delete file" }));
    await waitFor(() => expect(server.callsTo("DELETE /attachments/:id")).toHaveLength(1));
    expect(server.call("DELETE /attachments/:id").params.id).toBe("a1");

    await user.click(screen.getByRole("button", { name: "Trash" }));
    await waitFor(() => expect(server.callsTo("GET /attachments").some((c) => c.query.get("deleted") === "true")).toBe(true));
    await user.click(await screen.findByRole("button", { name: "Restore" }));
    await waitFor(() => expect(server.callsTo("POST /attachments/:id/restore")).toHaveLength(1));
  });

  it("offers no upload, delete or version to someone who may only read", async () => {
    installFakeApi({
      ...routes(["org.view", "site.view", "doc.view"], [file("a1", "contract.pdf", { canManage: false })]),
      "GET /organizations/:id": ok({ ...NORTHWIND, canManageDocumentation: false }),
    });
    renderApp("/organizations/o1?tab=files");
    await screen.findByRole("list", { name: "Files" });
    expect(screen.queryByRole("button", { name: "Upload a file" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /^Delete / })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /new version/ })).not.toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Download contract.pdf" })).toBeInTheDocument();
  });

  it("lets a person who manages platform settings change the quota and the server's limit", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: true, permissions: [...DOC, "settings.manage"] as never })),
      ...routes([...DOC, "settings.manage"]),
      "GET /organizations/:id/documentation/usage": ok({ ...USAGE, deployment: { usedBytes: 2 * 1024 ** 3, limitBytes: 20 * 1024 ** 3 } }),
      "PUT /organizations/:id/documentation/quota": noContent,
      "PUT /documentation/storage-limit": noContent,
    });
    renderApp("/organizations/o1?tab=files");
    const storage = (await screen.findByRole("heading", { name: "Storage" })).closest("section")!;
    expect(await within(storage).findByRole("progressbar", { name: "This server, all organizations" })).toHaveAttribute("aria-valuenow", "10");
    await user.click(within(storage).getByRole("button", { name: "Change limits" }));
    const form = await screen.findByRole("dialog", { name: "Change storage limits" });
    await user.clear(within(form).getByLabelText("Quota for this organization (GiB)"));
    await user.type(within(form).getByLabelText("Quota for this organization (GiB)"), "2.5");
    await user.clear(within(form).getByLabelText("Limit for the whole server (GiB)"));
    await user.type(within(form).getByLabelText("Limit for the whole server (GiB)"), "40");
    await user.click(within(form).getByRole("button", { name: "Save" }));
    expect(await screen.findByText("Storage limits saved.")).toBeInTheDocument();
    expect(server.call("PUT /organizations/:id/documentation/quota").body).toEqual({ quotaBytes: 2.5 * 1024 ** 3 });
    expect(server.call("PUT /documentation/storage-limit").body).toEqual({ limitBytes: 40 * 1024 ** 3 });
  });
});

describe("files kept with a site", () => {
  it("lists a site's files under its own Files tab", async () => {
    const server = installFakeApi({
      ...routes(DOC, [file("a2", "floor plan.pdf", { subject: "site", siteId: "s1" })]),
      "GET /sites/:id": ok(HQ),
    });
    renderApp("/sites/s1?tab=files");
    expect(await screen.findByRole("link", { name: "Download floor plan.pdf" })).toBeInTheDocument();
    expect(server.call("GET /attachments").query.get("subject")).toBe("site:s1");
  });
});
