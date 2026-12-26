import { describe, expect, it } from "vitest";
import { fireEvent, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Design } from "../../api/wallpaperTypes";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView, unreportedRoutes } from "../../test/fakeApi";
import { device, org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { anchorAt, boxOf, newId, placement, sampleLines } from "./wallpaper/layout";

// Settings > Session wallpaper (ADR-0142): the organizations' designs and the visual editor.

const SHA = "a".repeat(64);

function design(): Design {
  return {
    schemaVersion: 1,
    background: { color: "#1b1f2a" },
    layers: [{ id: "layer-1", type: "text", anchor: "top-left", x: 10, y: 10, text: "Host {device.name}", font: "sans", size: 2.5, maxWidth: 40, color: "#ffffff", align: "left", lineSpacing: 1.25 }],
  };
}

function routes(extra: Record<string, ReturnType<typeof ok>> = {}) {
  return {
    ...baseRoutes(sessionView()),
    ...unreportedRoutes(),
    "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }),
    "GET /devices": ok({ items: [device("d1", "ACCT-LT-014")] }),
    "GET /wallpaper": ok({
      default: "builtin",
      designs: [{ id: "builtin", name: "EasyRMM default" }, { id: "w1", name: "House brand" }],
      organizations: [{ id: "o1", name: "Northwind Traders", show: true, design: "default" }],
    }),
    "PUT /wallpaper/organizations/:id": noContent,
    "PUT /wallpaper/default": noContent,
    "GET /wallpaper/designs/:id": ok({ id: "w1", name: "House brand", document: design() }),
    "PUT /wallpaper/designs/:id": ok({}),
    "POST /wallpaper/designs": ok({ id: "w1", name: "New one", document: design() }),
    "DELETE /wallpaper/designs/:id": noContent,
    "POST /wallpaper/designs/:id/assets": ok({ sha256: SHA }),
    "POST /wallpaper/designs/:id/preview": ok({ png: "iVBORw0KGgo=", missing: ["device.user"] }),
    ...extra,
  };
}

const saved = (server: ReturnType<typeof installFakeApi>) => (server.call("PUT /wallpaper/designs/:id", server.callsTo("PUT /wallpaper/designs/:id").length - 1).body as { name: string; document: Design }).document;

describe("Settings > Session wallpaper", () => {
  it("assigns designs, switches an organization off and sets the default", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=session-wallpaper");
    await user.selectOptions(await screen.findByLabelText("Design for Northwind Traders"), "w1");
    await user.click(screen.getByLabelText("Show on remote sessions for Northwind Traders"));
    await user.selectOptions(screen.getByLabelText("Organizations without a design of their own use"), "w1");
    await waitFor(() => expect(server.callsTo("PUT /wallpaper/default").map((c) => c.body)).toEqual([{ design: "w1" }]));
    expect(server.callsTo("PUT /wallpaper/organizations/:id").map((c) => c.body)).toEqual([{ design: "w1" }, { show: false }]);
  });

  it("makes a design as a copy and deletes one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=session-wallpaper");
    await user.click(await screen.findByRole("button", { name: "Delete House brand" }));
    await user.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /wallpaper/designs/:id")).toHaveLength(1));
    await user.click(screen.getByRole("button", { name: "New design" }));
    await user.type(screen.getByLabelText(/^Name/), "New one");
    await user.click(screen.getByRole("button", { name: "Create" }));
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/settings/session-wallpaper/designs/w1"));
    expect(server.call("POST /wallpaper/designs").body).toEqual({ name: "New one", copyOf: "builtin" });
  });

  it("adds a text layer, inserts a field, undoes, redoes and saves", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings/session-wallpaper/designs/w1");
    await user.click(await screen.findByRole("button", { name: "Add text" }));
    const text = screen.getByLabelText("Text");
    await user.clear(text);
    await user.type(text, "User: ");
    await user.selectOptions(screen.getByLabelText("Insert a field"), "device.user");
    expect(text).toHaveValue("User: {device.user}");
    const stage = screen.getByTestId("wallpaper-stage");
    expect(within(stage).getByText("User: NORTHWIND\\j.rivera")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Undo" }));
    expect(text).toHaveValue("User: ");
    await user.click(screen.getByRole("button", { name: "Redo" }));
    expect(text).toHaveValue("User: {device.user}");

    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /wallpaper/designs/:id")).toHaveLength(1));
    expect(saved(server).layers[1]).toMatchObject({ id: "layer-2", type: "text", text: "User: {device.user}", anchor: "bottom-left" });
  });

  it("moves a dragged layer to the anchor and offsets of where it is dropped, and nudges and deletes with keys", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings/session-wallpaper/designs/w1");
    const stage = await screen.findByTestId("wallpaper-stage");
    stage.getBoundingClientRect = () => new DOMRect(0, 0, 1000, 500);
    const layer = within(stage).getByRole("button", { name: /^Layer:/ });
    layer.getBoundingClientRect = () => new DOMRect(100, 50, 100, 50);

    // The box is at 10%,10% and 10 by 10 percent; 780 px right and 380 px down puts it near the bottom right.
    fireEvent.pointerDown(layer, { button: 0, clientX: 150, clientY: 60 });
    fireEvent.pointerMove(stage, { clientX: 930, clientY: 440 });
    fireEvent.pointerUp(stage);
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /wallpaper/designs/:id")).toHaveLength(1));
    expect(saved(server).layers[0]).toMatchObject({ anchor: "bottom-right", x: 2, y: 3 });

    // Against a right anchor, the left arrow grows the offset.
    fireEvent.keyDown(layer, { key: "ArrowLeft" });
    fireEvent.keyDown(layer, { key: "ArrowUp", shiftKey: true });
    fireEvent.keyUp(layer);
    await waitFor(() => expect(screen.getByRole("button", { name: "Save" })).toBeEnabled());
    await user.click(screen.getByRole("button", { name: "Save" }));
    await waitFor(() => expect(server.callsTo("PUT /wallpaper/designs/:id")).toHaveLength(2));
    expect(saved(server).layers[0]).toMatchObject({ x: 2.5, y: 8 });

    fireEvent.keyDown(layer, { key: "Delete" });
    expect(within(stage).queryByRole("button", { name: /^Layer:/ })).not.toBeInTheDocument();
    fireEvent.keyDown(window, { key: "z", ctrlKey: true });
    expect(within(stage).getByRole("button", { name: /^Layer:/ })).toBeInTheDocument();
  });

  it("uploads a picture and a wallpaper, resizes, and previews on a device", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings/session-wallpaper/designs/w1");
    const file = new File(["x"], "logo.png", { type: "image/png" });
    await user.upload(await screen.findByLabelText("Add picture file"), file);
    const stage = screen.getByTestId("wallpaper-stage");
    stage.getBoundingClientRect = () => new DOMRect(0, 0, 1000, 500);
    const handle = await screen.findByTestId("resize-handle");
    fireEvent.pointerDown(handle, { button: 0, clientX: 0, clientY: 0 });
    fireEvent.pointerMove(stage, { clientX: 50, clientY: 0 });
    fireEvent.pointerUp(stage);
    expect(screen.getByLabelText("Width (% of screen)")).toHaveValue(20);

    await user.click(screen.getByRole("button", { name: "Background" }));
    await user.upload(screen.getByLabelText("Add wallpaper file"), file);
    await user.selectOptions(await screen.findByLabelText("Fit"), "tile");
    await user.click(screen.getByLabelText("Darken or lighten behind the text"));
    await user.click(screen.getByRole("radio", { name: "4:3" }));

    await user.click(screen.getByRole("button", { name: "Preview on a device" }));
    await user.selectOptions(await screen.findByLabelText("Device"), "d1");
    expect(await screen.findByAltText("The wallpaper as this device draws it")).toBeInTheDocument();
    expect(screen.getByText(/Signed-in user\./)).toBeInTheDocument();
    const body = server.call("POST /wallpaper/designs/:id/preview").body as { width: number; height: number; document: Design };
    expect([body.width, body.height]).toEqual([1280, 960]);
    expect(body.document.background).toMatchObject({ image: SHA, fit: "tile", overlay: { opacity: 0.35 } });
    expect(body.document.layers[1]).toMatchObject({ type: "image", image: SHA, width: 20 });
  });

  it("edits the built-in design as a copy that becomes the default", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=session-wallpaper");
    expect(await screen.findByRole("link", { name: "View EasyRMM default" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Delete EasyRMM default" })).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Edit EasyRMM default" }));
    const dialog = screen.getByRole("dialog");
    expect(within(dialog).getByLabelText(/^Name/)).toHaveValue("Session wallpaper");
    expect(within(dialog).getByRole("checkbox", { name: /Show it instead of the built-in design/ })).toBeChecked();
    await user.click(within(dialog).getByRole("button", { name: "Create and edit" }));
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/settings/session-wallpaper/designs/w1"));
    expect(server.call("POST /wallpaper/designs").body).toEqual({ name: "Session wallpaper", copyOf: "builtin" });
    expect(server.callsTo("PUT /wallpaper/default").map((c) => c.body)).toEqual([{ design: "w1" }]);
  });

  it("leaves the default alone when the copy is not to replace the built-in", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(routes());
    renderApp("/settings?tab=session-wallpaper");
    await user.click(await screen.findByRole("button", { name: "Edit EasyRMM default" }));
    await user.click(screen.getByRole("checkbox", { name: /Show it instead of the built-in design/ }));
    await user.click(screen.getByRole("button", { name: "Create and edit" }));
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/settings/session-wallpaper/designs/w1"));
    expect(server.callsTo("PUT /wallpaper/default")).toHaveLength(0);
  });

  it("opens the editor on the copy even when making it the default fails", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ "PUT /wallpaper/default": fail(500, "internal", "database down") }));
    renderApp("/settings?tab=session-wallpaper");
    await user.click(await screen.findByRole("button", { name: "Edit EasyRMM default" }));
    await user.click(screen.getByRole("button", { name: "Create and edit" }));
    await waitFor(() => expect(screen.getByTestId("location")).toHaveTextContent("/settings/session-wallpaper/designs/w1"));
    expect(await screen.findByText(/could not be made the default/)).toBeInTheDocument();
  });

  it("shows the built-in design read only, with Edit making a copy", async () => {
    const user = userEvent.setup();
    installFakeApi(routes({ "GET /wallpaper/designs/:id": ok({ id: "builtin", name: "EasyRMM default", document: design() }) }));
    renderApp("/settings/session-wallpaper/designs/builtin");
    await user.click(await screen.findByRole("button", { name: "Edit" }));
    expect(within(screen.getByRole("dialog")).getByRole("button", { name: "Create and edit" })).toBeInTheDocument();
    await user.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Cancel" }));
    expect(screen.queryByRole("button", { name: "Save" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Add text" })).not.toBeInTheDocument();
  });
});

describe("wallpaper layout", () => {
  it("places, boxes and anchors layers, and fills lines", () => {
    const layer = design().layers[0]!;
    expect(placement({ ...layer, anchor: "center", x: 1, y: -2 })).toEqual({ left: "51%", top: "48%", transform: "translate(-50%, -50%)" });
    expect(placement({ ...layer, anchor: "bottom-right" })).toEqual({ right: "10%", bottom: "10%" });
    for (const anchor of ["top-left", "top", "top-right", "left", "center", "right", "bottom-left", "bottom", "bottom-right"] as const) {
      const dropped = anchorAt(boxOf({ ...layer, anchor, x: anchor === "top" || anchor === "center" || anchor === "bottom" ? 4 : 8, y: anchor === "left" || anchor === "center" || anchor === "right" ? 5 : 9 }, 10, 10));
      expect(dropped.anchor).toBe(anchor);
    }
    expect(sampleLines("A\t{org.name}\n{nothing}")).toEqual([{ label: "A", value: "Northwind Traders", column: true }, { label: "", value: "{nothing}", column: false }]);
    expect(newId({ ...design(), layers: [{ ...layer, id: "layer-2" }] })).toBe("layer-3");
  });
});
