import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { DocPage, PageRevision } from "../../api/pageTypes";
import { baseRoutes, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { device, history, inventory, metrics, org } from "../../test/fixtures";
import { renderApp, renderWithProviders } from "../../test/render";
import { AssetPages } from "./PageAssetLinks";

const DOC = ["org.view", "org.manage", "site.view", "site.manage", "doc.view", "doc.manage", "doc.view_restricted"] as const;
const NORTHWIND = org("o1", "Northwind Traders", { canManageDocumentation: true, canManage: true });

const page = (id: string, title: string, extra: Partial<DocPage> = {}): DocPage => ({
  id,
  organizationId: "o1",
  siteId: null,
  deviceId: null,
  title,
  format: "markdown",
  section: "",
  pinned: false,
  restricted: false,
  revision: 1,
  version: 1,
  createdBy: "ada@example.com",
  updatedBy: "ada@example.com",
  createdAt: "2026-12-01T10:00:00Z",
  updatedAt: "2026-12-01T10:00:00Z",
  canManage: true,
  canRestrict: true,
  ...extra,
});

const routes = (permissions: readonly string[] = DOC, items: DocPage[] = [page("p1", "Network map", { body: "# Map\nrouter **r1**", section: "Network", pinned: true }), page("p2", "Contract", { restricted: true, body: "terms" })]) => ({
  ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...permissions] as never })),
  "GET /organizations/:id": ok(NORTHWIND),
  "GET /organizations/:id/sites": ok({ items: [] }),
  "GET /organizations/:id/contacts": ok({ items: [] }),
  "GET /pages": ok({ items: items.map(({ body: _body, ...rest }) => rest) }),
  "GET /pages/:id": (r: { params: Record<string, string> }) => ok(items.find((p) => p.id === r.params.id)),
  "GET /pages/:id/links": ok({ assets: [] }),
  "GET /organizations/:id/assets": ok({ items: [], total: 0 }),
  "GET /attachments": ok({ items: [] }),
  "GET /audit": ok({ items: [] }),
});

describe("the documentation tab", () => {
  it("lists pages by section with pinned ones marked, and shows a page rendered", async () => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp("/organizations/o1?tab=documentation");
    const list = await screen.findByRole("list", { name: "Pages in Network" });
    expect(within(list).getByRole("button", { name: /Network map/ })).toBeInTheDocument();
    expect(screen.getByRole("list", { name: "Pages" })).toHaveTextContent("Restricted");
    await user.click(within(list).getByRole("button", { name: /Network map/ }));
    expect(await screen.findByRole("heading", { name: "Map" })).toBeInTheDocument();
    expect(screen.getByText("r1").tagName).toBe("STRONG");
    expect(screen.getByRole("heading", { name: "Files on this page" })).toBeInTheDocument();
  });

  it("offers no new page, edit or export to someone who may only read", async () => {
    installFakeApi({
      ...routes(["org.view", "site.view", "doc.view"], [page("p1", "Network map", { canManage: false, canRestrict: false })]),
      "GET /organizations/:id": ok(org("o1", "Northwind Traders", { canManageDocumentation: false, canManage: false })),
    });
    renderApp("/organizations/o1?tab=documentation");
    await screen.findByRole("list", { name: "Pages" });
    expect(screen.queryByRole("button", { name: "New page" })).not.toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Export the documentation" })).not.toBeInTheDocument();
  });

  it("creates a page; a line that looks like a secret is shown by number and saved only when acknowledged", async () => {
    const user = userEvent.setup();
    let posts = 0;
    const server = installFakeApi({
      ...routes(DOC, []),
      "POST /pages": (r) => {
        posts += 1;
        const b = r.body as { acknowledgeSecrets?: boolean; body: string };
        if (!b.acknowledgeSecrets) return { status: 409, body: { error: { code: "secret_like_text", message: "Some lines look like a password.", lines: [2] } } };
        return { status: 201, body: page("p9", "Router", { body: b.body }) };
      },
    });
    renderApp("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: "New page" }));
    await user.type(screen.getByLabelText(/^Title/), "Router");
    await user.type(screen.getByLabelText("Text"), "uplink: wan1{Enter}password: hunter2hunter2");
    await user.click(screen.getByRole("button", { name: "Save" }));
    const dialog = await screen.findByRole("dialog", { name: "This looks like a password or a key" });
    expect(within(dialog).getByRole("list", { name: "Lines that look like secrets" })).toHaveTextContent("Line 2: password: hunter2hunter2");
    expect(server.call("POST /pages").query.get("subject")).toBe("organization:o1");
    await user.click(within(dialog).getByRole("button", { name: "Save anyway" }));
    await waitFor(() => expect(posts).toBe(2));
    expect(server.call("POST /pages", 1).body).toMatchObject({ title: "Router", acknowledgeSecrets: true });
    expect(await screen.findByText("Saved.")).toBeInTheDocument();
  });

  it("saves a change with the version it was made from, and shows both texts when the page has moved on", async () => {
    const user = userEvent.setup();
    const theirs = page("p1", "Network map", { body: "their text", version: 3, updatedBy: "grace@example.com" });
    let reads = 0;
    const server = installFakeApi({
      ...routes(DOC, [page("p1", "Network map", { body: "old text", version: 2 })]),
      "GET /pages/:id": () => {
        reads += 1;
        return ok(reads <= 2 ? page("p1", "Network map", { body: "old text", version: 2 }) : theirs);
      },
      "PATCH /pages/:id": () => ({ status: 409, body: { error: { code: "page_changed", message: "grace@example.com saved this page at 2026-12-01 10:00 UTC, after you opened it." } } }),
    });
    renderApp("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: /Network map/ }));
    const card = (await screen.findByRole("heading", { name: "Network map" })).closest("section")!;
    await user.click(within(card).getByRole("button", { name: "Edit" }));
    const text = await screen.findByLabelText("Text");
    await user.clear(text);
    await user.type(text, "my text");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(server.call("PATCH /pages/:id").body).toMatchObject({ body: "my text", baseVersion: 2 });
    const dialog = await screen.findByRole("dialog", { name: "Someone saved this page after you opened it" });
    expect(within(dialog).getByLabelText("Their version")).toHaveTextContent("their text");
    expect(within(dialog).getByLabelText("Your version")).toHaveTextContent("my text");
    await user.click(within(dialog).getByRole("button", { name: "Keep editing mine on their version" }));
    expect(screen.getByLabelText("Text")).toHaveValue("my text");
  });

  it("asks before leaving an edit with changes", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(DOC, []));
    renderApp("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: "New page" }));
    await user.type(screen.getByLabelText(/^Title/), "Draft");
    await user.click(screen.getByRole("button", { name: "Cancel" }));
    const dialog = await screen.findByRole("dialog", { name: "Leave without saving?" });
    await user.click(within(dialog).getByRole("button", { name: "Discard changes" }));
    expect(await screen.findByRole("button", { name: "New page" })).toBeInTheDocument();
  });

  it("inserts Markdown from the toolbar and previews it", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(DOC, []));
    renderApp("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: "New page" }));
    await user.click(screen.getByRole("button", { name: "Bold" }));
    expect(screen.getByLabelText("Text")).toHaveValue("**bold text**");
    await user.click(screen.getByRole("radio", { name: "Preview" }));
    expect(screen.getByLabelText("Preview").querySelector("strong")).toHaveTextContent("bold text");
  });

  it("shows the history with a diff, restores a version, and lets an administrator redact", async () => {
    const user = userEvent.setup();
    const rev = (n: number, body: string, extra: Partial<PageRevision> = {}): PageRevision => ({
      id: `r${n}`, pageId: "p1", number: n, title: "Network map", format: "markdown", body, sha256: "ab".repeat(32), size: body.length,
      authorName: n === 2 ? "grace@example.com" : "ada@example.com", note: "", createdAt: "2026-12-01T10:00:00Z", lastSavedAt: "2026-12-01T10:0" + n + ":00Z", redacted: false, current: n === 2, ...extra,
    });
    const server = installFakeApi({
      ...routes(DOC, [page("p1", "Network map", { body: "b", version: 2, revision: 2 })]),
      "GET /pages/:id/revisions": ok({ items: [rev(2, "line one\nline TWO", { body: undefined }), rev(1, "line one\nline two", { body: undefined })] }),
      "GET /pages/:id/revisions/:n": (r) => ok(r.params.n === "2" ? rev(2, "line one\nline TWO") : rev(1, "line one\nline two")),
      "POST /pages/:id/revisions/:n/restore": ok(page("p1", "Network map")),
      "POST /pages/:id/revisions/:n/redact": noContent,
    });
    renderApp("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: /Network map/ }));
    await user.click(await screen.findByRole("button", { name: "History" }));
    const dialog = await screen.findByRole("dialog", { name: "History of Network map" });
    const changes = await within(dialog).findByLabelText("Changes");
    await waitFor(() => expect(changes).toHaveTextContent("- line two"));
    expect(changes).toHaveTextContent("+ line TWO");
    expect(dialog).toHaveTextContent(/SHA-256 (ab){32}/);
    await user.click(within(dialog).getByRole("button", { name: /Version 1/ }));
    await user.click(await within(dialog).findByRole("button", { name: "Redact" }));
    const redact = await screen.findByRole("dialog", { name: "Redact version 1" });
    await user.type(within(redact).getByLabelText("Reason"), "a password was pasted");
    await user.click(within(redact).getByRole("button", { name: "Redact" }));
    await waitFor(() => expect(server.callsTo("POST /pages/:id/revisions/:n/redact")).toHaveLength(1));
    expect(server.call("POST /pages/:id/revisions/:n/redact").body).toEqual({ reason: "a password was pasted" });
    await user.click(await within(dialog).findByRole("button", { name: "Restore this version" }));
    await waitFor(() => expect(server.callsTo("POST /pages/:id/revisions/:n/restore")).toHaveLength(1));
    expect(server.call("POST /pages/:id/revisions/:n/restore").body).toEqual({ baseVersion: 2 });
  });

  it("searches, with matches marked and nothing in an excerpt parsed as markup", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /search": ok({
        more: false,
        hits: [
          { kind: "page", id: "p1", title: "Network map", organizationId: "o1", siteId: null, excerpt: "the \u0002firewall\u0003 <img src=x onerror=alert(1)>", updatedAt: "2026-12-01T10:00:00Z" },
          { kind: "field", id: "v1", title: "Alarm code word", organizationId: "o1", siteId: "s1", subject: "site:s1", subjectName: "HQ", excerpt: "swordfish", updatedAt: "2026-12-01T10:00:00Z" },
          { kind: "credential", id: "c1", title: "Edge firewall", organizationId: "o1", siteId: null, updatedAt: "2026-12-01T10:00:00Z" },
        ],
      }),
    });
    renderApp("/organizations/o1?tab=documentation");
    const field = await screen.findByLabelText("Search");
    await user.type(field, "fw");
    expect(screen.getByRole("button", { name: "Search" })).toBeDisabled();
    await user.clear(field);
    await user.type(field, "firewall");
    await user.click(screen.getByRole("button", { name: "Search" }));
    const results = await screen.findByRole("list", { name: "Search results" });
    expect(server.call("GET /search").query.get("organizationId")).toBe("o1");
    expect(results.querySelector("mark")).toHaveTextContent("firewall");
    expect(results.querySelector("img")).toBeNull();
    expect(within(results).getByRole("link", { name: "Alarm code word of HQ" })).toHaveAttribute("href", "/sites/s1");
    expect(within(results).getByRole("link", { name: "Credential: Edge firewall" })).toHaveAttribute("href", "/organizations/o1?tab=credentials");
    await user.click(within(results).getByRole("button", { name: /Network map/ }));
    expect(await screen.findByRole("heading", { name: "Map" })).toBeInTheDocument();
  });

  it("empties the trash and offers the export, for an organization administrator", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(DOC, [page("p3", "Old", { deletedAt: "2026-12-01T10:00:00Z" })]), "DELETE /organizations/:id/pages/trash": ok({ deleted: 1 }) });
    renderApp("/organizations/o1?tab=documentation");
    expect(await screen.findByRole("link", { name: "Export the documentation" })).toHaveAttribute("href", "/api/v1/organizations/o1/documentation/export");
    await user.click(screen.getByRole("button", { name: "Trash" }));
    await user.click(await screen.findByRole("button", { name: "Empty the trash now" }));
    const confirm = await screen.findByRole("dialog", { name: "Empty the trash" });
    await user.click(within(confirm).getByRole("button", { name: "Delete for good" }));
    await waitFor(() => expect(server.callsTo("DELETE /organizations/:id/pages/trash")).toHaveLength(1));
  });
});

describe("pages about a device", () => {
  it("shows them on the device's Documentation tab, and makes new ones there", async () => {
    const user = userEvent.setup();
    const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
    const server = installFakeApi({
      ...routes(),
      "GET /devices/:id": ok(device("d1", "DB-01", { platform: "linux", agent: AGENT, organizationId: "o1" })),
      "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
      "GET /devices/:id/metrics": ok(history()),
      "GET /pages": (r) => ok({ items: r.query.get("subject") === "device:d1" ? [page("p5", "Runbook", { deviceId: "d1" })] : [] }),
      "POST /pages": ok(page("p6", "Reboot", { deviceId: "d1" })),
    });
    renderApp("/devices/d1?tab=docs");
    expect(await screen.findByRole("button", { name: /Runbook/ })).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "New page" }));
    await user.type(screen.getByLabelText(/^Title/), "Reboot");
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("POST /pages")).toHaveLength(1));
    expect(server.call("POST /pages").query.get("subject")).toBe("device:d1");
  });

  it.each([
    [DOC, true],
    [["org.view", "site.view", "doc.view"], false],
  ] as const)("shows the device's files below its pages, with upload only for who may manage (%s)", async (permissions, manage) => {
    const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
    const server = installFakeApi({
      ...routes(permissions, []),
      "GET /devices/:id": ok(device("d1", "DB-01", { platform: "linux", agent: AGENT, organizationId: "o1" })),
      "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
      "GET /devices/:id/metrics": ok(history()),
    });
    renderApp("/devices/d1?tab=docs");
    const files = (await screen.findByRole("heading", { name: "Files for this device" })).closest("section")!;
    expect(await within(files).findByText("No files yet")).toBeInTheDocument();
    expect(server.call("GET /attachments").query.get("subject")).toBe("device:d1");
    expect(within(files).queryByRole("button", { name: "Upload a file" }) !== null).toBe(manage);
  });
});

describe("assets a page is about", () => {
  const ASSETS = [
    { id: "a1", name: "Core switch", kind: "switch", siteId: "s1" },
    { id: "a2", name: "Edge router", kind: "router", siteId: "s1" },
    { id: "a3", name: "Plant PLC", kind: "other", siteId: "s1" },
  ];

  it("shows the linked assets and saves the changed set", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /pages/:id/links": ok({ assets: [ASSETS[0]] }),
      "GET /organizations/:id/assets": ok({ items: ASSETS, total: 3 }),
      "PUT /pages/:id/links": (r) => ok({ assets: ASSETS.filter((a) => (r.body as { assets: string[] }).assets.includes(a.id)) }),
    });
    renderApp("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: /Network map/ }));
    const linked = await screen.findByRole("list", { name: "Linked assets" });
    expect(within(linked).getByText("Core switch")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Change" }));
    const dialog = await screen.findByRole("dialog", { name: "Assets this page is about" });
    expect(within(dialog).getByRole("checkbox", { name: "Core switch" })).toBeChecked();
    await user.type(within(dialog).getByLabelText("Find an asset"), "r");
    expect(within(dialog).queryByRole("checkbox", { name: "Plant PLC" })).not.toBeInTheDocument();
    await user.click(within(dialog).getByRole("checkbox", { name: "Edge router" }));
    await user.click(within(dialog).getByRole("checkbox", { name: "Core switch" }));
    await user.click(within(dialog).getByRole("button", { name: "Save links" }));
    expect(await screen.findByText("The links were saved.")).toBeInTheDocument();
    expect(server.call("PUT /pages/:id/links").body).toEqual({ assets: ["a2"] });
  });

  it("offers no change to someone who may only read", async () => {
    installFakeApi({
      ...routes(["org.view", "site.view", "doc.view"], [page("p1", "Network map", { canManage: false, canRestrict: false, body: "x" })]),
      "GET /organizations/:id": ok(org("o1", "Northwind Traders", { canManageDocumentation: false, canManage: false })),
      "GET /pages/:id/links": ok({ assets: [ASSETS[1]] }),
    });
    const user = userEvent.setup();
    renderApp("/organizations/o1?tab=documentation");
    await user.click(await screen.findByRole("button", { name: /Network map/ }));
    expect(within(await screen.findByRole("list", { name: "Linked assets" })).getByText("Edge router")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Change" })).not.toBeInTheDocument();
  });

  it("opens a page named in the address", async () => {
    installFakeApi(routes());
    renderApp("/organizations/o1?tab=documentation&page=p1");
    expect(await screen.findByRole("heading", { name: "Map" })).toBeInTheDocument();
    expect(await screen.findByRole("heading", { name: "Assets this page is about" })).toBeInTheDocument();
  });

  it("lists on an asset the pages that link to it", async () => {
    installFakeApi({
      ...baseRoutes(sessionView()),
      "GET /assets/:id/pages": ok({ items: [page("p1", "Network map", { section: "Network" })] }),
    });
    renderWithProviders(<AssetPages assetId="a1" organizationId="o1" />);
    const link = await screen.findByRole("link", { name: "Network map" });
    expect(link).toHaveAttribute("href", "/organizations/o1?tab=documentation&page=p1");
  });

  it("shows nothing on an asset no page links to", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), "GET /assets/:id/pages": ok({ items: [] }) });
    renderWithProviders(<AssetPages assetId="a1" organizationId="o1" />);
    await waitFor(() => expect(screen.queryByText("Pages about this asset")).not.toBeInTheDocument());
  });
});
