import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
import { baseRoutes, installFakeApi, ok, sessionView } from "../test/fakeApi";
import { org } from "../test/fixtures";
import { renderApp } from "../test/render";
import { contextOf, targetOf, type Item } from "./targets";

const ORG = "11111111-1111-4111-8111-111111111111";
const FOUND = {
  organization: null,
  groups: [
    { kind: "organization", items: [{ kind: "organization", id: "o1", name: "Northwind Traders" }], more: 0, capped: false },
    { kind: "site", items: [{ kind: "site", id: "s1", name: "North Yard", organizationId: "o1", organizationName: "Northwind Traders" }], more: 3, capped: false },
  ],
};

const routes = (found: unknown = FOUND) => ({
  ...baseRoutes(sessionView()),
  "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
  "GET /search/all": ok(found),
});

/** The page a result opens reads its own data; only the address matters here. */
const location = () => screen.getByTestId("location").textContent;

describe("universal search", () => {
  it("opens with Ctrl+K, Cmd+K and / from a page, but not while typing", async () => {
    const user = userEvent.setup();
    installFakeApi(routes());
    renderApp("/organizations");
    await screen.findByRole("link", { name: "Northwind Traders" });
    for (const keys of ["{Control>}k{/Control}", "{Meta>}k{/Meta}", "/"]) {
      await user.keyboard(keys);
      const box = await screen.findByRole("combobox", { name: "Search everything" });
      await waitFor(() => expect(box).toHaveFocus());
      expect(box).toHaveValue("");
      await user.keyboard("{Escape}");
      await waitFor(() => expect(screen.queryByRole("combobox", { name: "Search everything" })).not.toBeInTheDocument());
    }
    await user.type(screen.getByLabelText("Search"), "a/b");
    expect(screen.queryByRole("combobox", { name: "Search everything" })).not.toBeInTheDocument();
  });

  it("groups results, moves with the arrows, opens with Enter and remembers what was opened", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    server.on("GET /sites/:id", ok({ id: "s1", organizationId: "o1", name: "North Yard" }));
    renderApp("/organizations");
    await user.click(await screen.findByRole("button", { name: "Search everything" }));
    expect(screen.getByText("Type at least two characters.")).toBeInTheDocument();
    await user.type(screen.getByRole("combobox"), "north");
    const sites = await screen.findByRole("group", { name: "Sites (4)" });
    expect(within(sites).getByText("3 more. Type more to narrow the search.")).toBeInTheDocument();
    expect(screen.getByRole("group", { name: "Organizations (1)" })).toBeInTheDocument();
    expect(server.call("GET /search/all").query.get("q")).toBe("north");
    const options = screen.getAllByRole("option");
    expect(options[0]).toHaveAttribute("aria-selected", "true");
    await user.keyboard("{ArrowDown}");
    expect(options[1]).toHaveAttribute("aria-selected", "true");
    await user.keyboard("{ArrowUp}{ArrowUp}");
    expect(options[1]).toHaveAttribute("aria-selected", "true");
    server.on("GET /sites/:id", ok({ id: "s1", organizationId: "o1", name: "North Yard" }));
    await user.keyboard("{Enter}");
    expect(location()).toBe("/sites/s1");
    server.unmatched.length = 0; // the site page's own reads

    await user.keyboard("{Control>}k{/Control}");
    const recent = await screen.findByRole("group", { name: "Recently opened" });
    expect(within(recent).getByRole("option")).toHaveTextContent("North Yard");
  });

  it("finds the console's own settings by name", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ organization: null, groups: [] }));
    renderApp("/organizations");
    await user.click(await screen.findByRole("button", { name: "Search everything" }));
    await user.type(screen.getByRole("combobox"), "keystore");
    expect(await screen.findByRole("option", { name: /Settings → Keystore/ })).toBeInTheDocument();
    expect(screen.queryByText("Nothing found.")).not.toBeInTheDocument();
  });

  it("offers this organization only when the person is inside one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes({ organization: { id: ORG, name: "Northwind Traders" }, groups: [] }));
    renderApp(`/organizations?organizationId=${ORG}`);
    await user.click(await screen.findByRole("button", { name: "Search everything" }));
    await user.type(screen.getByRole("combobox"), "zz");
    await user.click(await screen.findByRole("checkbox", { name: "This organization only (Northwind Traders)" }));
    await waitFor(() => expect(server.callsTo("GET /search/all").at(-1)?.query.get("only")).toBe("true"));
    expect(server.call("GET /search/all").query.get("organizationId")).toBe(ORG);
    expect(await screen.findByText("Nothing found.")).toBeInTheDocument();
  });
});

describe("where a result leads", () => {
  const item = (kind: Item["kind"], extra: Partial<Item> = {}): Item => ({ kind, id: "x", name: "A b", organizationId: "o", ...extra });
  const yes = () => true;
  const no = () => false;

  it("links every kind", () => {
    expect(targetOf(item("device"), yes)).toBe("/devices/x");
    expect(targetOf(item("group"), yes)).toBe("/groups/x");
    expect(targetOf(item("script"), yes)).toBe("/scripts/x");
    expect(targetOf(item("job"), yes)).toBe("/jobs/x");
    expect(targetOf(item("alert"), yes)).toBe("/alerts?alert=x");
    expect(targetOf(item("user"), yes)).toBe("/users/x");
    expect(targetOf(item("page", { siteId: "s" }), yes)).toBe("/sites/s?tab=documentation&page=x");
    expect(targetOf(item("page", { deviceId: "d" }), yes)).toBe("/devices/d?tab=docs&page=x");
    expect(targetOf(item("credential"), yes)).toBe("/organizations/o?tab=credentials");
    expect(targetOf(item("reference", { siteId: "s" }), yes)).toBe("/sites/s?tab=credentials");
    expect(targetOf(item("contact", { siteId: "s" }), yes)).toBe("/organizations/o?tab=contacts");
    expect(targetOf(item("contact", { siteId: "s" }), no)).toBe("/sites/s");
    expect(targetOf(item("asset", { siteId: "s" }), yes)).toBe("/sites/s?tab=assets&q=A%20b");
    expect(targetOf(item("asset", { deviceId: "d" }), yes)).toBe("/devices/d?tab=asset");
    expect(targetOf(item("field", { subject: "contact:c" }), yes)).toBe("/organizations/o?tab=contacts");
    expect(targetOf(item("field", { subject: "asset:a", siteId: "s" }), yes)).toBe("/sites/s?tab=assets");
    expect(targetOf(item("field", { subject: "organization:o" }), yes)).toBe("/organizations/o");
  });

  it("reads where the person is from the address", () => {
    expect(contextOf(`/organizations/${ORG}`, "")).toEqual({ organizationId: ORG });
    expect(contextOf(`/patching/devices/${ORG}`, "")).toEqual({ deviceId: ORG });
    expect(contextOf("/devices/add", "?siteId=s1")).toEqual({ siteId: "s1" });
    expect(contextOf("/", "")).toEqual({});
  });
});
