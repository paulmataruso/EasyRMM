import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, installFakeApi, noContent, ok, sessionView } from "../../test/fakeApi";
import { org } from "../../test/fixtures";
import { renderApp } from "../../test/render";
import { duration } from "./ExecutionHistory";
import { connect, describe as describeNode, edgePath, removeNode, wouldLoop, type Workflow, type WorkflowGraph, type WorkflowRun } from "./model";

const location = () => screen.getByTestId("location").textContent;

const MANAGER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "automation.view", "automation.manage"] });
const VIEWER = sessionView({ isSuperAdmin: false, permissions: ["org.view", "automation.view"] });

function workflow(id: string, name: string, extra: Partial<Workflow> = {}): Workflow {
  return {
    id,
    organizationId: "o1",
    name,
    description: "",
    graph: { nodes: [], edges: [] },
    enabled: false,
    createdBy: "u1",
    createdAt: "2026-11-01T10:00:00Z",
    updatedAt: "2026-11-02T10:00:00Z",
    canManage: true,
    ...extra,
  };
}

const GRAPH: WorkflowGraph = {
  nodes: [
    { id: "t", type: "trigger", config: { kind: "alert" }, position: { x: 20, y: 20 } },
    { id: "c", type: "condition", config: { kind: "platform", value: "windows" }, position: { x: 260, y: 20 } },
    { id: "a", type: "action", config: { kind: "add_tag", tag: "win" }, position: { x: 500, y: 20 } },
  ],
  edges: [
    { source: "t", target: "c" },
    { source: "c", target: "a", label: "true" },
  ],
};

function routes(session = MANAGER) {
  return { ...baseRoutes(session), "GET /organizations": ok({ items: [org("o1", "Northwind Traders")] }) };
}

describe("graph helpers", () => {
  it("connects nodes, refusing repeats, loops and the trigger", () => {
    expect(connect(GRAPH, "t", "a").edges).toHaveLength(3);
    expect(connect(GRAPH, "t", "c")).toBe(GRAPH);
    expect(connect(GRAPH, "a", "c", "true")).toBe(GRAPH);
    expect(connect(GRAPH, "a", "t")).toBe(GRAPH);
    expect(connect(GRAPH, "c", "c", "false")).toBe(GRAPH);
    expect(wouldLoop(GRAPH.edges, "a", "t")).toBe(true);
    expect(wouldLoop(GRAPH.edges, "t", "a")).toBe(false);
  });

  it("removes a node with its connections", () => {
    const g = removeNode(GRAPH, "c");
    expect(g.nodes.map((n) => n.id)).toEqual(["t", "a"]);
    expect(g.edges).toEqual([]);
  });

  it("describes nodes and draws edges from the right to the left side", () => {
    expect(describeNode(GRAPH.nodes[0]!)).toBe("An alert opens");
    expect(describeNode(GRAPH.nodes[1]!)).toBe("Device platform is windows");
    expect(describeNode(GRAPH.nodes[2]!)).toBe("Add a tag: win");
    expect(describeNode({ id: "d", type: "delay", config: { minutes: 5 }, position: { x: 0, y: 0 } })).toBe("Wait 5 min");
    const { d } = edgePath(GRAPH.nodes[0]!, GRAPH.nodes[1]!);
    expect(d.startsWith("M 210 59 ")).toBe(true);
    expect(d.endsWith(" 260 59")).toBe(true);
  });

  it("says how long a run took", () => {
    expect(duration({ startedAt: "2026-11-01T10:00:00Z", completedAt: null })).toBe("running");
    expect(duration({ startedAt: "2026-11-01T10:00:00Z", completedAt: null, state: "waiting" })).toBe("waiting");
    expect(duration({ startedAt: "2026-11-01T10:00:00Z", completedAt: "2026-11-01T10:00:00.2Z" })).toBe("under a second");
    expect(duration({ startedAt: "2026-11-01T10:00:00Z", completedAt: "2026-11-01T10:05:09Z" })).toBe("5 min 9 s");
  });
});

describe("automations page", () => {
  it("lists workflows and turns one on", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /automations": ok({ items: [workflow("w1", "Offline Windows", { graph: GRAPH }), workflow("w2", "Nightly", { enabled: true })] }),
      "PUT /automations/:id": (r) => ok(workflow(r.params.id!, "Offline Windows", { enabled: true })),
    });
    renderApp("/automations");
    const table = await screen.findByRole("table");
    const rows = within(table).getAllByRole("row").slice(1);
    expect(rows).toHaveLength(2);
    expect(within(rows[0]!).getByRole("link", { name: "Offline Windows" })).toHaveAttribute("href", "/automations/w1");
    // Named in its column, and under the workflow's name where a narrow screen hides the column.
    expect(within(rows[0]!).getAllByText("Northwind Traders")).toHaveLength(2);
    expect(within(rows[1]!).getByText("On")).toBeInTheDocument();

    await user.click(within(rows[0]!).getByRole("button", { name: "Turn on Offline Windows" }));
    await waitFor(() => expect(server.callsTo("PUT /automations/:id")).toHaveLength(1));
    expect(server.call("PUT /automations/:id").body).toEqual({ enabled: true });
    expect(await screen.findByText("Turned on Offline Windows.")).toBeInTheDocument();
  });

  it("creates a workflow and opens it on the canvas", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /automations": ok({ items: [] }),
      "POST /automations": (r) => ok(workflow("w9", (r.body as { name: string }).name)),
      "GET /automations/:id": ok(workflow("w9", "Reboot nag")),
    });
    renderApp("/automations");
    expect(await screen.findByText("No workflows yet")).toBeInTheDocument();
    await user.click(screen.getAllByRole("button", { name: /New workflow|Build the first one/ })[0]!);
    const dialog = await screen.findByRole("dialog");
    // One organization: chosen for them.
    await user.type(within(dialog).getByLabelText(/Name/), "Reboot nag");
    await user.click(within(dialog).getByRole("button", { name: "Create" }));
    await waitFor(() => expect(location()).toBe("/automations/w9"));
    expect(server.call("POST /automations").body).toMatchObject({ organizationId: "o1", name: "Reboot nag", enabled: false, graph: { nodes: [], edges: [] } });
  });

  it("deletes after confirming", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /automations": ok({ items: [workflow("w1", "Old one")] }),
      "DELETE /automations/:id": noContent,
    });
    renderApp("/automations");
    await user.click(await screen.findByRole("button", { name: "Delete Old one" }));
    const dialog = await screen.findByRole("dialog");
    await user.click(within(dialog).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /automations/:id")).toHaveLength(1));
  });

  it("offers a viewer no way to change anything", async () => {
    installFakeApi({ ...routes(VIEWER), "GET /automations": ok({ items: [workflow("w1", "Offline Windows", { canManage: false })] }) });
    renderApp("/automations");
    await screen.findByRole("link", { name: "Offline Windows" });
    expect(screen.queryByRole("button", { name: "New workflow" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Turn on/ })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Delete/ })).not.toBeInTheDocument();
  });

  it("is in the main menu for those who may view it, and takes the Organizations tree", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes(), "GET /automations": ok({ items: [] }) });
    renderApp("/automations");
    expect(await screen.findByRole("tree", { name: "Automations: organizations, sites, groups and devices" })).toBeInTheDocument();
    const nav = screen.getByRole("navigation", { name: "Main" });
    await user.click(within(nav).getByRole("button", { name: "Back to the main menu" }));
    expect(await within(nav).findByRole("link", { name: "Automations" })).toHaveAttribute("href", "/automations");
  });
});

describe("workflow editor", () => {
  it("builds a graph from the palette and saves it", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /automations/:id": ok(workflow("w1", "Builder")),
      "PUT /automations/:id": (r) => ok(workflow("w1", "Builder", { graph: (r.body as { graph: WorkflowGraph }).graph })),
    });
    renderApp("/automations/w1");
    await screen.findByText("Start with a trigger: add one from the left.");
    const save = screen.getByRole("button", { name: "Save" });
    expect(save).toBeDisabled();

    await user.click(screen.getByRole("button", { name: "Add trigger" }));
    await user.selectOptions(await screen.findByLabelText("Starts when"), "schedule");
    await user.type(screen.getByLabelText(/Schedule/), "30 2 * * *");
    await user.click(screen.getByRole("button", { name: "Add action" }));
    await user.type(await screen.findByLabelText("Tag"), "nightly");
    expect(screen.getByRole("button", { name: "Action action-1: Add a tag: nightly" })).toBeInTheDocument();

    // A second trigger is refused.
    await user.click(screen.getByRole("button", { name: "Add trigger" }));
    expect(await screen.findByText("A workflow has one trigger.")).toBeInTheDocument();

    // Connect the trigger to the action.
    await user.click(screen.getByRole("button", { name: "Connect trigger-1 to the next step" }));
    expect(screen.getByText(/Choose the node that comes next/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: /^Action action-1/ }));
    expect(document.querySelector('[data-edge="trigger-1>action-1"]')).not.toBeNull();

    expect(save).toBeEnabled();
    await user.click(save);
    await waitFor(() => expect(server.callsTo("PUT /automations/:id")).toHaveLength(1));
    const body = server.call("PUT /automations/:id").body as { graph: WorkflowGraph; name: string };
    expect(body.name).toBe("Builder");
    expect(body.graph.nodes.map((n) => [n.id, n.type])).toEqual([
      ["trigger-1", "trigger"],
      ["action-1", "action"],
    ]);
    expect(body.graph.nodes[0]!.config).toEqual({ kind: "schedule", cron: "30 2 * * *" });
    expect(body.graph.nodes[1]!.config).toEqual({ kind: "add_tag", tag: "nightly" });
    expect(body.graph.edges).toEqual([{ source: "trigger-1", target: "action-1" }]);
    expect(await screen.findByText("Saved.")).toBeInTheDocument();
  });

  it("branches a condition and removes connections and nodes", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes(), "GET /automations/:id": ok(workflow("w1", "Branchy", { graph: GRAPH })) });
    renderApp("/automations/w1");
    await user.click(await screen.findByRole("button", { name: /^Condition c/ }));
    const panel = screen.getByRole("group", { name: "Condition settings" });
    expect(within(panel).getByText("Leads to")).toBeInTheDocument();
    expect(within(panel).getByText(/true: Action a/)).toBeInTheDocument();
    await user.click(within(panel).getByRole("button", { name: "Remove the connection to a" }));
    expect(document.querySelector('[data-edge="c>a"]')).toBeNull();

    // Connect the false answer to the action instead.
    await user.click(screen.getByRole("button", { name: "Connect c when false" }));
    await user.click(screen.getByRole("button", { name: /^Action a/ }));
    expect(document.querySelector('[data-edge="c>a"]')).not.toBeNull();
    expect(screen.getByText("false")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: /^Condition c/ }));
    await user.click(screen.getByRole("button", { name: "Delete this node" }));
    expect(document.querySelector('[data-node="c"]')).toBeNull();
    expect(document.querySelector('[data-edge="t>c"]')).toBeNull();
  });

  it("refuses a loop with a message", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes(), "GET /automations/:id": ok(workflow("w1", "Loopy", { graph: GRAPH })) });
    renderApp("/automations/w1");
    await user.click(await screen.findByRole("button", { name: "Connect a to the next step" }));
    await user.click(screen.getByRole("button", { name: /^Condition c/ }));
    expect(await screen.findByText(/That connection is not possible/)).toBeInTheDocument();
    expect(document.querySelectorAll("[data-edge]")).toHaveLength(2);
  });

  it("shows the server's reason when a workflow cannot be turned on", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...routes(),
      "GET /automations/:id": ok(workflow("w1", "Half built", { graph: GRAPH })),
      "PUT /automations/:id": { status: 422, body: { error: { code: "validation_failed", message: "Some fields need attention.", fields: { graph: "The workflow loops back on itself." } } } },
    });
    renderApp("/automations/w1");
    await user.click(await screen.findByRole("button", { name: "Save and turn on" }));
    expect(await screen.findByText("Not saved")).toBeInTheDocument();
    expect(screen.getAllByText(/loops back on itself/).length).toBeGreaterThan(0);
  });

  it("says what each device event means", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes(), "GET /automations/:id": ok(workflow("w1", "Devices")) });
    renderApp("/automations/w1");
    await user.click(await screen.findByRole("button", { name: "Add trigger" }));
    await user.selectOptions(screen.getByLabelText("Starts when"), "device_offline");
    expect(screen.getByText(/missed three check-ins/)).toBeInTheDocument();
    expect(screen.queryByText("Not firing yet")).not.toBeInTheDocument();
  });

  it("runs a saved workflow by hand", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(),
      "GET /automations/:id": ok(workflow("w1", "Runnable", { graph: GRAPH, enabled: true })),
      "POST /automations/:id/execute": { status: 202, body: { executionId: "x1" } },
    });
    renderApp("/automations/w1");
    await user.click(await screen.findByRole("button", { name: "Run now" }));
    await waitFor(() => expect(server.callsTo("POST /automations/:id/execute")).toHaveLength(1));
    expect(await screen.findByText(/Its steps appear under History/)).toBeInTheDocument();
  });

  it("lets a viewer look but not change", async () => {
    installFakeApi({ ...routes(VIEWER), "GET /automations/:id": ok(workflow("w1", "Read only", { graph: GRAPH, canManage: false })) });
    renderApp("/automations/w1");
    expect(await screen.findByRole("button", { name: "Add trigger" })).toBeDisabled();
    expect(screen.queryByRole("button", { name: "Save" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Connect/ })).not.toBeInTheDocument();
  });
});

describe("execution history", () => {
  const RUN: WorkflowRun = {
    id: "x1",
    workflowId: "w1",
    workflowName: "Offline Windows",
    organizationId: "o1",
    triggerEvent: { kind: "alert", alertName: "Offline" },
    state: "failed",
    startedAt: "2026-11-02T10:00:00Z",
    completedAt: "2026-11-02T10:00:03Z",
    error: 'action "a": no such script',
  };

  it("lists runs and shows a run's steps", async () => {
    const user = userEvent.setup();
    installFakeApi({
      ...routes(),
      "GET /automations/:id": ok(workflow("w1", "Offline Windows")),
      "GET /automations/:id/executions": ok({ items: [RUN, { ...RUN, id: "x2", state: "completed", error: undefined, triggerEvent: { kind: "manual", by: "alex@example.com" } }] }),
      "GET /automation-executions/:id": ok({
        ...RUN,
        steps: [
          { id: "s1", seq: 1, nodeId: "t", nodeType: "trigger", state: "completed", startedAt: null, completedAt: null },
          { id: "s2", seq: 2, nodeId: "a", nodeType: "action", state: "failed", startedAt: null, completedAt: null, error: "no such script" },
          { id: "s3", seq: 3, nodeId: "m", nodeType: "action", state: "skipped", startedAt: null, completedAt: null },
        ],
      }),
    });
    renderApp("/automations/w1/history");
    const table = await screen.findByRole("table");
    const rows = within(table).getAllByRole("row").slice(1);
    expect(rows).toHaveLength(2);
    expect(within(rows[0]!).getByText("Alert: Offline")).toBeInTheDocument();
    expect(within(rows[0]!).getByText("failed")).toBeInTheDocument();
    expect(within(rows[1]!).getByText("Run by alex@example.com")).toBeInTheDocument();
    expect(screen.getByText("Choose a run to see its steps.")).toBeInTheDocument();

    await user.click(within(rows[0]!).getByRole("button"));
    await waitFor(() => expect(location()).toBe("/automations/w1/history?execution=x1"));
    const steps = within(await screen.findByRole("list", { name: "Steps" })).getAllByRole("listitem");
    expect(steps).toHaveLength(3);
    expect(within(steps[1]!).getByText("no such script")).toBeInTheDocument();
    expect(within(steps[1]!).getByText("failed")).toBeInTheDocument();
    expect(within(steps[2]!).getByText("skipped")).toBeInTheDocument();
    expect(screen.getByText(/no such script/, { selector: "p.bg-danger-soft" })).toBeInTheDocument();
  });

  it("says when nothing has run", async () => {
    installFakeApi({
      ...routes(),
      "GET /automations/:id": ok(workflow("w1", "Quiet")),
      "GET /automations/:id/executions": ok({ items: [] }),
    });
    renderApp("/automations/w1/history");
    expect(await screen.findByText("Nothing has run yet")).toBeInTheDocument();
  });
});
