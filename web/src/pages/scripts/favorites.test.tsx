import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Script } from "../../api/types";
import { baseRoutes, fail, installFakeApi, ok, sessionView, type FakeRequest } from "../../test/fakeApi";
import { org, script, site } from "../../test/fixtures";
import { renderApp } from "../../test/render";

const SESSION = sessionView({ permissions: ["org.view", "site.view", "script.view", "script.run", "job.view"] });

/** A server that keeps the favourite flags the way the real one does, for one person. */
function library() {
  const scripts: Script[] = [script("sc1", "Disk usage", { description: "Free space." }), script("sc2", "Restart print spooler", { shell: "sh" })];
  return {
    scripts,
    routes: {
      ...baseRoutes(SESSION),
      "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
      "GET /sites": ok({ items: [site("s1", "o1", "Head office")] }),
      "GET /scripts": () => ok({ items: scripts }),
      "GET /scripts/:id": (r: FakeRequest) => ok({ ...scripts.find((s) => s.id === r.params.id), body: "df -h\n" }),
      "GET /jobs": ok({ items: [] }),
      "PUT /scripts/:id/favorite": (r: FakeRequest) => {
        const s = scripts.find((x) => x.id === r.params.id)!;
        s.favorite = true;
        return ok(s);
      },
      "DELETE /scripts/:id/favorite": (r: FakeRequest) => {
        const s = scripts.find((x) => x.id === r.params.id)!;
        s.favorite = false;
        return { status: 204 };
      },
    },
  };
}

describe("favourite scripts", () => {
  it("stars and unstars a script in the list, and the name says what the next press does", async () => {
    const user = userEvent.setup();
    const lib = library();
    const server = installFakeApi(lib.routes);
    renderApp("/scripts");

    const star = await screen.findByRole("button", { name: "Add Disk usage to your favourites" });
    expect(star).toHaveAttribute("aria-pressed", "false");
    // The row is a link to the script; the star does not open it.
    await user.click(star);
    expect(screen.getByTestId("location")).toHaveTextContent("/scripts");
    await waitFor(() => expect(server.callsTo("PUT /scripts/:id/favorite")).toHaveLength(1));
    expect(server.call("PUT /scripts/:id/favorite").path).toBe("/scripts/sc1/favorite");

    const starred = await screen.findByRole("button", { name: "Remove Disk usage from your favourites" });
    expect(starred).toHaveAttribute("aria-pressed", "true");
    // Another script is unaffected.
    expect(screen.getByRole("button", { name: "Add Restart print spooler to your favourites" })).toBeInTheDocument();

    await user.click(starred);
    await waitFor(() => expect(server.callsTo("DELETE /scripts/:id/favorite")).toHaveLength(1));
    expect(await screen.findByRole("button", { name: "Add Disk usage to your favourites" })).toBeInTheDocument();
  });

  it("stars a script from its own page", async () => {
    const user = userEvent.setup();
    const lib = library();
    const server = installFakeApi(lib.routes);
    renderApp("/scripts/sc2");

    await user.click(await screen.findByRole("button", { name: "Add Restart print spooler to your favourites" }));
    await waitFor(() => expect(server.call("PUT /scripts/:id/favorite").path).toBe("/scripts/sc2/favorite"));
    expect(await screen.findByRole("button", { name: "Remove Restart print spooler from your favourites" })).toBeInTheDocument();
  });

  it("says when the star could not be set", async () => {
    const user = userEvent.setup();
    const lib = library();
    installFakeApi({ ...lib.routes, "PUT /scripts/:id/favorite": fail(404, "not_found", "Not found.") });
    renderApp("/scripts");

    await user.click(await screen.findByRole("button", { name: "Add Disk usage to your favourites" }));
    const alert = await screen.findByRole("alert");
    expect(within(alert).getByText("Not found.")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Add Disk usage to your favourites" })).toBeInTheDocument();
  });
});
