import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Asset } from "../../api/assetTypes";
import { baseRoutes, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { contact, org, place, site } from "../../test/fixtures";
import { renderApp, renderWithProviders } from "../../test/render";
import { AssetDialog } from "../assets/AssetPanel";

const dialog = (name: string) => screen.findByRole("dialog", { name });
const DOC = ["org.view", "org.manage", "site.view", "site.manage", "doc.view", "doc.manage"] as const;
const WARNING = (lines: number[]) => ({ status: 409, body: { error: { code: "secret_like_text", message: "Some lines look like a password, a key or a token.", lines } } });

describe("the warning on notes that look like secrets", () => {
  it("shows the lines of a contact's note and saves anyway only when told", async () => {
    const user = userEvent.setup();
    let calls = 0;
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...DOC] })),
      "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
      "GET /organizations/:id/sites": ok({ items: [] }),
      "GET /organizations/:id/contacts": ok({ items: [] }),
      "POST /organizations/:id/contacts": (r) => {
        calls++;
        return (r.body as { acknowledgeSecrets?: boolean }).acknowledgeSecrets ? { status: 201, body: contact("c9", "Kim Example") } : WARNING([2]);
      },
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/organizations/o1?tab=contacts");
    await user.click(await screen.findByRole("button", { name: "Add contact" }));
    const form = await dialog("New contact");
    await user.type(within(form).getByLabelText(/^Name/), "Kim Example");
    await user.type(within(form).getByLabelText("Note"), "Call after 5{Enter}wifi password: hunter2");
    await user.click(within(form).getByRole("button", { name: "Add contact" }));
    const warning = await dialog("This looks like a password or a key");
    expect(within(warning).getByLabelText("Lines that look like secrets")).toHaveTextContent("Line 2: wifi password: hunter2");
    expect(calls).toBe(1);
    // Going back keeps the form and sends nothing more.
    await user.click(within(warning).getByRole("button", { name: "Go back and edit" }));
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "This looks like a password or a key" })).not.toBeInTheDocument());
    expect(within(form).getByLabelText("Note")).toHaveValue("Call after 5\nwifi password: hunter2");
    expect(calls).toBe(1);
    await user.click(within(form).getByRole("button", { name: "Add contact" }));
    await user.click(within(await dialog("This looks like a password or a key")).getByRole("button", { name: "Save anyway" }));
    expect(await screen.findByText("Contact “Kim Example” added.")).toBeInTheDocument();
    expect(server.callsTo("POST /organizations/:id/contacts").at(-1)!.body).toMatchObject({ acknowledgeSecrets: true, note: "Call after 5\nwifi password: hunter2" });
  });

  it("warns about a place's name and sends the change with the acknowledgement", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...DOC] })),
      "GET /sites/:id": ok(site("s1", "o1", "Head office")),
      "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
      "GET /sites/:id/places": ok({ items: [place("p1", "s1", "Main")] }),
      "GET /organizations/:id/contacts": ok({ items: [] }),
      "PATCH /places/:id": (r) => ((r.body as { acknowledgeSecrets?: boolean }).acknowledgeSecrets ? ok(place("p1", "s1", "Main pin: 4821")) : WARNING([1])),
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/sites/s1?tab=places");
    await user.click(await screen.findByRole("button", { name: "Edit Main" }));
    const form = await dialog("Edit place");
    const name = within(form).getByLabelText(/^Name/);
    await user.clear(name);
    await user.type(name, "Main pin: 4821");
    await user.click(within(form).getByRole("button", { name: "Save changes" }));
    const warning = await dialog("This looks like a password or a key");
    expect(within(warning).getByLabelText("Lines that look like secrets")).toHaveTextContent("Line 1: Main pin: 4821");
    await user.click(within(warning).getByRole("button", { name: "Save anyway" }));
    await waitFor(() => expect(server.callsTo("PATCH /places/:id")).toHaveLength(2));
    expect(server.callsTo("PATCH /places/:id")[1]!.body).toEqual({ name: "Main pin: 4821", acknowledgeSecrets: true });
  });

  it("warns about an asset's notes", async () => {
    const user = userEvent.setup();
    const a = { id: "a1", organizationId: "o1", siteId: "s1", kind: "server", status: "in_use", notes: "Rack 2", fields: [], links: [] } as unknown as Asset;
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...DOC] })),
      "PATCH /assets/:id": (r) => ((r.body as { acknowledgeSecrets?: boolean }).acknowledgeSecrets ? ok(a) : WARNING([3])),
      "GET /audit": ok({ items: [] }),
      "DELETE /unused": noContent,
    });
    renderWithProviders(<AssetDialog asset={a} open onClose={() => undefined} invalidate={[]} />);
    const form = await dialog("Edit asset record");
    const notes = within(form).getByRole("textbox", { name: /Notes/ });
    await user.clear(notes);
    await user.type(notes, "Rack 2{Enter}back door{Enter}token = abcdef123456");
    await user.click(within(form).getByRole("button", { name: "Save changes" }));
    const warning = await dialog("This looks like a password or a key");
    expect(within(warning).getByLabelText("Lines that look like secrets")).toHaveTextContent("Line 3: token = abcdef123456");
    await user.click(within(warning).getByRole("button", { name: "Save anyway" }));
    await waitFor(() => expect(server.callsTo("PATCH /assets/:id")).toHaveLength(2));
    expect(server.callsTo("PATCH /assets/:id")[1]!.body).toEqual({ notes: "Rack 2\nback door\ntoken = abcdef123456", acknowledgeSecrets: true });
  });

  it("lets an import go on with such notes only when the box is checked", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...baseRoutes(sessionView({ isSuperAdmin: false, permissions: [...DOC] })),
      "GET /organizations/:id": ok(org("o1", "Northwind Traders")),
      "GET /organizations/:id/sites": ok({ items: [] }),
      "GET /organizations/:id/contacts": ok({ items: [] }),
      "POST /organizations/:id/contacts/import": (r) =>
        r.query.get("acknowledgeSecrets") === "true"
          ? ok({ dryRun: r.query.get("dryRun") === "true", applied: r.query.get("dryRun") === "false", rows: 1, created: 1, updated: 0, unchanged: 0, errors: [] })
          : ok({ dryRun: true, applied: false, rows: 1, created: 0, updated: 0, unchanged: 0, errors: [{ row: 1, column: "note", message: "Lines 1 look like a password, a key or a token." }] }),
      "GET /audit": ok({ items: [] }),
    });
    renderApp("/organizations/o1?tab=contacts");
    await user.click(await screen.findByRole("button", { name: "Import" }));
    const dlg = await dialog("Import contacts");
    await user.upload(within(dlg).getByLabelText("Choose a CSV file"), new File(["name,note\nAnn,token: abcd1234\n"], "c.csv", { type: "text/csv" }));
    expect(await within(dlg).findByText("Lines 1 look like a password, a key or a token.")).toBeInTheDocument();
    await user.click(within(dlg).getByLabelText(/Import notes that look like passwords/));
    expect(await within(dlg).findByText("The file is ready to import")).toBeInTheDocument();
    expect(server.callsTo("POST /organizations/:id/contacts/import").map((c) => c.query.get("acknowledgeSecrets"))).toEqual([null, "true"]);
    await user.click(within(dlg).getByRole("button", { name: /^Import 1 rows/ }));
    await waitFor(() => expect(server.callsTo("POST /organizations/:id/contacts/import").at(-1)!.query.get("dryRun")).toBe("false"));
    expect(server.callsTo("POST /organizations/:id/contacts/import").at(-1)!.query.get("acknowledgeSecrets")).toBe("true");
  });
});
