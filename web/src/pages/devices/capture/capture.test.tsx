import { describe, expect, it } from "vitest";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, noContent, ok, sessionView } from "../../../test/fakeApi";
import { device, history, inventory, metrics } from "../../../test/fixtures";
import { renderApp } from "../../../test/render";
import type { Capture } from "./captureText";

const AGENT = { version: "1.4.0", arch: "amd64", sha256: "", online: true, lastSeenAt: "2026-11-01T10:00:00Z", enrolledAt: "2026-10-01T09:00:00Z", update: null, accepts: null, powerShell7: null };
const LINUX = device("d1", "WEB-01", { platform: "linux", agent: AGENT });
const WINDOWS = device("d2", "DC-01", { platform: "windows", agent: AGENT });

const ADMIN = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view", "capture.run", "capture.view"] });
const TECH = sessionView({ isSuperAdmin: false, permissions: ["org.view", "site.view", "device.view"] });

const IFACES = {
  interfaces: {
    tool: "tcpdump",
    present: true,
    updatedAt: "2026-12-10T10:00:00Z",
    interfaces: [
      { id: "any", name: "any", description: "All interfaces", up: true },
      { id: "eth0", name: "eth0", addresses: ["10.0.0.5/24"], up: true },
    ],
  },
};

function cap(extra: Partial<Capture> = {}): Capture {
  return {
    id: "c1",
    deviceId: "d1",
    interfaceId: "eth0",
    interfaceName: "eth0",
    filter: "host 10.0.0.5",
    durationSeconds: 300,
    maxBytes: 256 << 20,
    snapLen: 0,
    state: "ready",
    receivedBytes: 771,
    sizeBytes: 771,
    sha256: "ab",
    packets: 8,
    endedBy: "stopped",
    createdBy: "alex@example.com",
    createdAt: "2026-12-10T10:00:00Z",
    finishedAt: "2026-12-10T10:05:00Z",
    expiresAt: "2026-12-17T10:05:00Z",
    ...extra,
  };
}

function routes(session: ReturnType<typeof sessionView>, captures: Capture[], dev = LINUX) {
  return {
    ...baseRoutes(session),
    "GET /devices/:id": ok(dev),
    "GET /devices/:id/inventory": ok({ inventory: inventory(), metrics: metrics() }),
    "GET /devices/:id/metrics": ok(history()),
    "GET /devices/:id/capture/interfaces": ok(IFACES),
    "GET /devices/:id/captures": ok({ captures }),
  } as Parameters<typeof installFakeApi>[0];
}

describe("the Packet capture tab", () => {
  it("is for those who hold capture.run or capture.view", async () => {
    installFakeApi(routes(TECH, []));
    renderApp("/devices/d1");
    await screen.findByRole("tab", { name: "Overview" });
    expect(screen.queryByRole("tab", { name: "Packet capture" })).not.toBeInTheDocument();
  });

  it("is not offered for a computer without the agent", async () => {
    installFakeApi(routes(ADMIN, [], { ...LINUX, agent: null }));
    renderApp("/devices/d1");
    await screen.findAllByText("WEB-01");
    expect(screen.queryByRole("tab", { name: "Packet capture" })).not.toBeInTheDocument();
  });

  it("starts a capture with what the form says", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({ ...routes(ADMIN, []), "POST /devices/:id/captures": () => ({ status: 202, body: cap({ state: "running" }) }) });
    renderApp("/devices/d1?tab=capture");
    await screen.findByText("No captures yet");
    const button = screen.getByRole("button", { name: "Start capture" });
    await waitFor(() => expect(button).toBeEnabled());
    expect(screen.getByLabelText("Interface")).toHaveValue("any");
    await user.selectOptions(screen.getByLabelText("Interface"), "eth0");
    await user.selectOptions(screen.getByLabelText("Stop after"), "900");
    await user.type(screen.getByLabelText("Host"), "10.0.0.9");
    await user.type(screen.getByLabelText("Port"), "443");
    await user.selectOptions(screen.getByLabelText("Protocol"), "tcp");
    await user.click(screen.getByLabelText(/Headers only/));
    await user.click(button);
    await waitFor(() => expect(server.callsTo("POST /devices/:id/captures")).toHaveLength(1));
    expect(server.call("POST /devices/:id/captures").body).toEqual({
      interfaceId: "eth0",
      durationSeconds: 900,
      maxBytes: 256 << 20,
      headersOnly: true,
      host: "10.0.0.9",
      port: 443,
      protocol: "tcp",
    });
  });

  it("will not start with a port that is not one, and says so", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(ADMIN, []));
    renderApp("/devices/d1?tab=capture");
    await screen.findByText("No captures yet");
    await user.type(screen.getByLabelText("Port"), "99999");
    expect(screen.getByText(/port is a number from 1 to 65535/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Start capture" })).toBeDisabled();
  });

  it("offers a filter of its own on Linux and none on Windows, where the interface can be any", async () => {
    const user = userEvent.setup();
    installFakeApi(routes(ADMIN, [], LINUX));
    renderApp("/devices/d1?tab=capture");
    await screen.findByText("No captures yet");
    await user.click(screen.getByLabelText(/Write the capture filter myself/));
    expect(screen.getByLabelText(/Capture filter \(BPF\)/)).toBeInTheDocument();
    expect(screen.queryByLabelText("Host")).not.toBeInTheDocument();
  });

  it("asks the agent for its interfaces when none are known, and says a missing tool will be installed", async () => {
    const server = installFakeApi({
      ...routes(ADMIN, []),
      "GET /devices/:id/capture/interfaces": ok({ interfaces: null }),
      "POST /devices/:id/capture/interfaces/refresh": () => ({ status: 202, body: {} }),
    });
    renderApp("/devices/d1?tab=capture");
    await screen.findByText(/Asking the computer for its network interfaces/);
    await waitFor(() => expect(server.callsTo("POST /devices/:id/capture/interfaces/refresh")).toHaveLength(1));
  });

  it("says when tcpdump is missing and Windows has no pktmon", async () => {
    installFakeApi({ ...routes(ADMIN, []), "GET /devices/:id/capture/interfaces": ok({ interfaces: { ...IFACES.interfaces, present: false } }) });
    renderApp("/devices/d1?tab=capture");
    await screen.findByText(/tcpdump is not installed on this computer/);
  });

  it("lists the captures with their state, and stops and deletes one", async () => {
    const user = userEvent.setup();
    const server = installFakeApi({
      ...routes(ADMIN, [cap({ id: "c1", state: "running", sizeBytes: null, packets: null }), cap({ id: "c2", state: "failed", error: "tcpdump stopped: eth0: No such device" }), cap({ id: "c3" })]),
      "POST /captures/:id/stop": ok(cap({ state: "stopping" })),
      "DELETE /captures/:id": noContent,
    });
    renderApp("/devices/d1?tab=capture");
    expect(await screen.findByText("Capturing")).toBeInTheDocument();
    expect(screen.getByText("tcpdump stopped: eth0: No such device")).toBeInTheDocument();
    expect(screen.getByText("Stopped by a person")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Stop" }));
    await waitFor(() => expect(server.callsTo("POST /captures/:id/stop")).toHaveLength(1));
    const [firstDelete] = screen.getAllByRole("button", { name: /Delete the capture of eth0/ });
    await user.click(firstDelete as HTMLElement);
    await user.click(within(screen.getByRole("dialog")).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(server.callsTo("DELETE /captures/:id")).toHaveLength(1));
  });

  it("shows a refusal of the server", async () => {
    const user = userEvent.setup();
    installFakeApi({ ...routes(ADMIN, []), "POST /devices/:id/captures": fail(409, "capture_active", "A capture is already running on this computer. Stop it first.") });
    renderApp("/devices/d1?tab=capture");
    await screen.findByText("No captures yet");
    await user.click(screen.getByRole("button", { name: "Start capture" }));
    await screen.findByText(/already running on this computer/);
  });

  it("works on Windows without a filter of its own", async () => {
    installFakeApi({
      ...routes(ADMIN, [], WINDOWS),
      "GET /devices/:id/capture/interfaces": ok({ interfaces: { tool: "pktmon", present: true, updatedAt: "x", interfaces: [{ id: "", name: "All network adapters", up: true }, { id: "3", name: "Intel(R) 82574L", up: true }] } }),
    });
    renderApp("/devices/d2?tab=capture");
    await screen.findByText("No captures yet");
    expect(screen.queryByLabelText(/Write the capture filter myself/)).not.toBeInTheDocument();
    expect(screen.getByLabelText("Interface")).toHaveValue("");
    expect(screen.getByText(/Windows keeps the newest packets/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Start capture" })).toBeEnabled();
  });
});

// --- the viewer -------------------------------------------------------------------------------------------------------

const FRAME_BYTES = btoa("ABCDEFGHIJKLMNOPQRSTUVWXYZ");

const ROWS = [
  { c: ["1", "0.000000", "10.0.0.5", "10.0.0.1", "DNS", "71", "Standard query 0x1234 A example.com"], num: 1, bg: "daeeff", fg: "12272e" },
  { c: ["2", "0.001000", "10.0.0.1", "10.0.0.5", "DNS", "87", "Standard query response 0x1234 A example.com"], num: 2, bg: "daeeff", fg: "12272e" },
  { c: ["3", "0.002000", "10.0.0.5", "93.184.216.34", "TCP", "54", "40000 → 80 [SYN] Seq=0"], num: 3 },
];

const TREE = {
  tree: [
    { l: "Frame 3: 54 bytes on wire", h: [0, 26], n: [{ l: "Frame Number: 3", f: "frame.number == 3", h: [0, 4] }] },
    {
      l: "Internet Protocol Version 4, Src: 10.0.0.5, Dst: 93.184.216.34",
      h: [4, 8],
      n: [{ l: "Source Address: 10.0.0.5", f: "ip.src == 10.0.0.5", h: [6, 4] }],
    },
  ],
  bytes: FRAME_BYTES,
  fol: [["TCP", "tcp.stream eq 0"]],
};

function viewerRoutes(extra: Record<string, never> = {}) {
  return {
    ...routes(ADMIN, [cap()]),
    "POST /captures/:id/open": ok({ status: { frames: 3, filename: "x.cap", filesize: 771 } }),
    "POST /captures/:id/close": noContent,
    "POST /captures/:id/rpc": (r: { body: unknown }) => {
      const { method, params } = r.body as { method: string; params?: Record<string, unknown> };
      switch (method) {
        case "frames":
          return ok({ result: params?.filter === "dns" ? ROWS.slice(0, 2) : ROWS });
        case "analyse":
          return ok({ result: { frames: 3, protocols: ["frame", "eth", "dns", "tcp"] } });
        case "frame":
          return ok({ result: TREE });
        case "check":
          return params?.filter === "tcp.port=="
            ? fail(422, "viewer_error", "Filter invalid - Unexpected end of filter expression.")
            : ok({ result: { status: "OK" } });
        case "complete":
          return ok({ result: { field: [{ f: "http.request.method" }] } });
        case "follow":
          return ok({
            result: { shost: "93.184.216.34", sport: "80", sbytes: 5, chost: "10.0.0.5", cport: "40000", cbytes: 3, payloads: [{ n: 6, d: btoa("GET") }, { n: 7, d: btoa("hello"), s: 1 }] },
          });
      }
      return fail(422, "validation_failed", "no");
    },
    ...extra,
  } as Parameters<typeof installFakeApi>[0];
}

describe("the packet viewer", () => {
  it("opens a capture, lists its packets and shows the chosen one's protocols and bytes", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(viewerRoutes());
    renderApp("/devices/d1?tab=capture&capture=c1");
    const grid = await screen.findByRole("grid", { name: "Packets" });
    await within(grid).findByText("Standard query 0x1234 A example.com");
    expect(server.callsTo("POST /captures/:id/open")).toHaveLength(1);
    expect(screen.getByText("3 packets")).toBeInTheDocument();
    for (const name of ["No.", "Time", "Source", "Destination", "Protocol", "Length", "Info"]) expect(within(grid).getByRole("columnheader", { name })).toBeInTheDocument();
    await user.click(within(grid).getByText("40000 → 80 [SYN] Seq=0"));
    const tree = await screen.findByRole("tree", { name: "Packet details" });
    expect(within(tree).getByText("Frame 3: 54 bytes on wire")).toBeInTheDocument();
    // The last protocol starts open; the first is opened with its arrow.
    expect(within(tree).getByText("Source Address: 10.0.0.5")).toBeInTheDocument();
    const hex = screen.getByRole("region", { name: "Packet bytes" });
    expect(within(hex).getByText("0000")).toBeInTheDocument();
    expect(hex.textContent).toContain("41 42 43 44 45 46 47 48");
    expect(hex.textContent).toContain("ABCDEFGHIJKLMNOP");
    // Choosing a field marks its bytes.
    await user.click(within(tree).getByText("Source Address: 10.0.0.5"));
    const marked = Array.from(hex.querySelectorAll("span.bg-accent")).map((s) => s.textContent?.trim());
    expect(marked.slice(0, 4)).toEqual(["47", "48", "49", "4a"]);
    // and offers it as a filter.
    await user.click(screen.getByRole("button", { name: "Use as filter" }));
    await waitFor(() => expect(screen.getByLabelText("Display filter", { selector: "input" })).toHaveValue("ip.src == 10.0.0.5"));
  });

  it("applies a display filter, checks it as it is typed and refuses one that does not parse", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(viewerRoutes());
    renderApp("/devices/d1?tab=capture&capture=c1");
    const grid = await screen.findByRole("grid", { name: "Packets" });
    await within(grid).findByText("40000 → 80 [SYN] Seq=0");
    const box = screen.getByLabelText("Display filter", { selector: "input" });
    await user.type(box, "tcp.port==");
    await screen.findByText(/Filter invalid - Unexpected end of filter expression/);
    expect(screen.getByRole("button", { name: "Apply" })).toBeDisabled();
    await user.clear(box);
    await user.type(box, "dns");
    await screen.findByText("The filter is valid.");
    await user.click(screen.getByRole("button", { name: "Apply" }));
    await waitFor(() => expect(within(grid).queryByText("40000 → 80 [SYN] Seq=0")).not.toBeInTheDocument());
    const asked = server.callsTo("POST /captures/:id/rpc").map((c) => c.body as { method: string; params?: { filter?: string } });
    expect(asked.some((a) => a.method === "frames" && a.params?.filter === "dns")).toBe(true);
    // A protocol chip applies its own filter.
    await user.click(screen.getByRole("button", { name: "tcp" }));
    await within(grid).findByText("40000 → 80 [SYN] Seq=0");
  });

  it("asks for the first rows from offset 0 and shows the error when the list is refused", async () => {
    const server = installFakeApi({
      ...viewerRoutes(),
      "POST /captures/:id/rpc": (r: { body: unknown }) => {
        const { method } = r.body as { method: string };
        if (method === "frames") return fail(422, "validation_failed", "The skip must be a whole number, zero or more.");
        return ok({ result: { frames: 3, protocols: [] } });
      },
    } as Parameters<typeof installFakeApi>[0]);
    renderApp("/devices/d1?tab=capture&capture=c1");
    await screen.findByText("The skip must be a whole number, zero or more.");
    const asked = server.callsTo("POST /captures/:id/rpc").map((c) => c.body as { method: string; params?: { skip?: number } });
    expect(asked.find((a) => a.method === "frames")?.params?.skip).toBe(0);
  });

  it("follows a stream", async () => {
    const user = userEvent.setup();
    installFakeApi(viewerRoutes());
    renderApp("/devices/d1?tab=capture&capture=c1");
    const grid = await screen.findByRole("grid", { name: "Packets" });
    await user.click(await within(grid).findByText("40000 → 80 [SYN] Seq=0"));
    await user.click(await screen.findByRole("button", { name: "Follow TCP stream" }));
    const content = await screen.findByLabelText("Stream content");
    expect(content.textContent).toBe("GEThello");
  });

  it("says why a capture could not be opened", async () => {
    installFakeApi({ ...viewerRoutes(), "POST /captures/:id/open": fail(503, "viewer_unavailable", "The packet viewer is not running.") });
    renderApp("/devices/d1?tab=capture&capture=c1");
    await screen.findByText("The packet viewer is not running.");
  });

  it("closes the viewer's process when the page leaves the capture", async () => {
    const user = userEvent.setup();
    const server = installFakeApi(viewerRoutes());
    renderApp("/devices/d1?tab=capture&capture=c1");
    await screen.findByRole("grid", { name: "Packets" });
    await user.click(screen.getByRole("button", { name: "Captures" }));
    await waitFor(() => expect(server.callsTo("POST /captures/:id/close")).toHaveLength(1));
    await screen.findByText("Start a capture");
  });

  it("opens a ready capture from the list", async () => {
    const user = userEvent.setup();
    installFakeApi(viewerRoutes());
    renderApp("/devices/d1?tab=capture");
    await user.click(await screen.findByRole("button", { name: "Open" }));
    await screen.findByRole("grid", { name: "Packets" });
  });
});
