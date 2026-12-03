import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import type { QuickAssistSession } from "../../api/types";
import { SUBPROTOCOL, TYPE_FRAME, TYPE_HELLO, TYPE_CONTROL, TYPE_INPUT, TYPE_VIEWER } from "../../lib/qadirect";
import { DirectViewer } from "./DirectViewer";
import { engineText } from "./QuickAssistPage";

class FakeSocket {
  static all: FakeSocket[] = [];
  static OPEN = 1;
  readyState = 1;
  binaryType = "";
  sent: Uint8Array[] = [];
  onopen: (() => void) | null = null;
  onmessage: ((e: MessageEvent) => void) | null = null;
  onclose: ((e: CloseEvent) => void) | null = null;
  constructor(
    public url: string,
    public protocol: string,
  ) {
    FakeSocket.all.push(this);
  }
  send(d: Uint8Array) {
    this.sent.push(d);
  }
  close() {}
}

const session = { id: "s1", deviceName: "FRONT-DESK", engine: "direct" } as QuickAssistSession;
const enc = new TextEncoder();
const json = (type: number, v: unknown) => new Uint8Array([type, ...enc.encode(JSON.stringify(v))]).buffer;
const sentTypes = (s: FakeSocket) => s.sent.map((m) => ({ type: m[0], body: new TextDecoder().decode(m.subarray(1)) }));

describe("Direct viewer", () => {
  const draw = vi.fn();
  beforeEach(() => {
    FakeSocket.all = [];
    vi.stubGlobal("WebSocket", FakeSocket);
    vi.stubGlobal("createImageBitmap", vi.fn().mockResolvedValue({ close: vi.fn() }));
    vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue({ drawImage: draw } as unknown as CanvasRenderingContext2D);
    draw.mockClear();
  });
  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("opens the session's stream with the Direct subprotocol and asks for the quality it shows", () => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    const ws = FakeSocket.all[0]!;
    expect(ws.url).toMatch(/\/api\/v1\/quickassist\/sessions\/s1\/direct$/);
    expect(ws.protocol).toBe(SUBPROTOCOL);
    expect(screen.getByRole("status")).toHaveTextContent("Connecting");
    act(() => ws.onopen?.());
    expect(screen.getByRole("status")).toHaveTextContent("Waiting for the computer");
    expect(sentTypes(ws)[0]).toEqual({ type: TYPE_VIEWER, body: '{"quality":60}' });
  });

  it("draws the pictures where they belong, and says when it is live", async () => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    const ws = FakeSocket.all[0]!;
    act(() => ws.onopen?.());
    act(() => ws.onmessage?.({ data: json(TYPE_HELLO, { v: 1, input: true, monitors: [{ id: 0, x: 0, y: 0, w: 800, h: 600, primary: true }] }) } as MessageEvent));
    const canvas = screen.getByLabelText(/The computer's screen/) as HTMLCanvasElement;
    await waitFor(() => expect(canvas.width).toBe(800));
    const frame = new Uint8Array([TYPE_FRAME, 0, 0, 10, 0, 20, 0, 4, 0, 4, 0, 0xff, 0xd8]).buffer;
    act(() => ws.onmessage?.({ data: frame } as MessageEvent));
    await waitFor(() => expect(draw).toHaveBeenCalledWith(expect.anything(), 10, 20));
    await waitFor(() => expect(screen.getByRole("status")).toHaveTextContent(/Live. First picture after/));
    // A picture of another screen is not drawn on this one.
    const other = new Uint8Array([TYPE_FRAME, 1, 0, 0, 0, 0, 0, 4, 0, 4, 0, 0xff, 0xd8]).buffer;
    act(() => ws.onmessage?.({ data: other } as MessageEvent));
    expect(draw).toHaveBeenCalledTimes(1);
  });

  it("says plainly when Windows shows a security prompt, which no engine can drive", () => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    const ws = FakeSocket.all[0]!;
    expect(screen.queryByRole("alert")).not.toBeInTheDocument();
    act(() => ws.onmessage?.({ data: json(TYPE_CONTROL, { secure: true, paused: false }) } as MessageEvent));
    expect(screen.getByRole("alert")).toHaveTextContent(/security prompt or the lock screen.*cannot see or control it/);
    act(() => ws.onmessage?.({ data: json(TYPE_CONTROL, { secure: false, paused: false }) } as MessageEvent));
    expect(screen.queryByRole("alert")).not.toBeInTheDocument();
  });

  it("sends the technician's mouse and keyboard, by physical key", () => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    const ws = FakeSocket.all[0]!;
    act(() => ws.onmessage?.({ data: json(TYPE_HELLO, { v: 1, input: true, monitors: [{ id: 0, x: 0, y: 0, w: 800, h: 600, primary: true }] }) } as MessageEvent));
    const canvas = screen.getByLabelText(/The computer's screen/) as HTMLCanvasElement;
    canvas.getBoundingClientRect = () => ({ left: 0, top: 0, width: 400, height: 300, right: 400, bottom: 300, x: 0, y: 0, toJSON: () => ({}) });
    fireEvent.mouseDown(canvas, { clientX: 100, clientY: 50, button: 2 });
    fireEvent.keyDown(canvas, { code: "KeyA" });
    fireEvent.keyUp(canvas, { code: "KeyA" });
    const inputs = sentTypes(ws).filter((m) => m.type === TYPE_INPUT);
    expect(inputs.map((m) => JSON.parse(m.body))).toEqual([
      { t: "md", m: 0, x: 200, y: 100, b: 2 }, // the picture is twice as large as the canvas shows
      { t: "kd", code: "KeyA" },
      { t: "ku", code: "KeyA" },
    ]);
  });

  it("says why the connection ended and reconnects on request", async () => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    act(() => FakeSocket.all[0]!.onclose?.({ reason: "the session ended" } as CloseEvent));
    expect(screen.getByRole("status")).toHaveTextContent("the session ended");
    fireEvent.click(screen.getByRole("button", { name: "Reconnect" }));
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2));
  });
});

describe("engineText", () => {
  const base = { steps: { accepted: "2026-12-03T10:00:00Z" } } as unknown as QuickAssistSession;
  it("names the engine and the time to the first picture", () => {
    const s = { ...base, engine: "direct", steps: { ...base.steps, directFirstFrame: "2026-12-03T10:00:01.400Z" } } as QuickAssistSession;
    expect(engineText(s)).toBe(". Engine: Direct. First picture 1.4 s after accept.");
  });
  it("says a fallback and why", () => {
    const s = { ...base, engine: "meshagent", engineNote: "direct could not start (not available on this computer)" } as QuickAssistSession;
    expect(engineText(s)).toContain("MeshAgent is used instead");
    expect(engineText(s)).toContain("direct could not start");
  });
  it("says nothing for a server that does not name engines", () => {
    expect(engineText({ ...base, engine: undefined })).toBe("");
  });
});
