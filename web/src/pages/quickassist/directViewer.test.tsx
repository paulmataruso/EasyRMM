import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { MemoryRouter, Route, Routes } from "react-router";
import type { QuickAssistSession } from "../../api/types";
import { SUBPROTOCOL, TYPE_CLIP, TYPE_CLIPSET, TYPE_CONTROL, TYPE_CURSOR, TYPE_FILE, TYPE_FILEACK, TYPE_FRAME, TYPE_HELLO, TYPE_INPUT, TYPE_VIEWER } from "../../lib/qadirect";
import { DirectViewer } from "./DirectViewer";
import { DirectScreenPage } from "./DirectScreenPage";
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
    expect(sentTypes(ws)[0]).toEqual({ type: TYPE_VIEWER, body: '{"quality":60,"monitor":0}' });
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

  const hello = (extra: object = {}) =>
    json(TYPE_HELLO, { v: 1, input: true, clipboard: true, files: true, monitors: [{ id: 0, x: 0, y: 0, w: 800, h: 600, primary: true, scale: 150 }], ...extra });
  const open = (extra: object = {}) => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    const ws = FakeSocket.all[0]!;
    act(() => ws.onopen?.());
    act(() => ws.onmessage?.({ data: hello(extra) } as MessageEvent));
    return ws;
  };
  const canvasOf = () => screen.getByLabelText(/The computer's screen/) as HTMLCanvasElement;

  it("follows the pointer's shape and says the user paused", () => {
    const ws = open();
    expect(canvasOf().style.cursor).toBe("default");
    act(() => ws.onmessage?.({ data: json(TYPE_CONTROL, { secure: false, paused: false, clipboard: true, files: true }) } as MessageEvent));
    act(() => ws.onmessage?.({ data: json(TYPE_CURSOR, { shape: "text" }) } as MessageEvent));
    expect(canvasOf().style.cursor).toBe("text");
    act(() => ws.onmessage?.({ data: json(TYPE_CONTROL, { secure: false, paused: true, clipboard: true, files: true }) } as MessageEvent));
    expect(canvasOf().style.cursor).toBe("not-allowed");
    expect(screen.getByRole("alert")).toHaveTextContent(/The user paused the session/);
    expect(screen.getByRole("button", { name: "Send a file" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Copy from the computer" })).toBeDisabled();
  });

  it("chooses a screen, says its scaling and sends the choice", () => {
    const ws = open({
      monitors: [
        { id: 0, x: 0, y: 0, w: 800, h: 600, primary: true, scale: 150 },
        { id: 1, x: 800, y: 0, w: 1024, h: 768, primary: false },
      ],
    });
    expect(screen.getByRole("option", { name: "Main screen (800x600, 150% scaling)" })).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText("Screen"), { target: { value: "1" } });
    expect(sentTypes(ws).at(-1)).toEqual({ type: TYPE_VIEWER, body: '{"monitor":1,"refresh":true}' });
    // The picture of the other screen is now the one drawn.
    const frame1 = new Uint8Array([2, 1, 0, 0, 0, 0, 0, 4, 0, 4, 0, 0xff, 0xd8]).buffer;
    act(() => ws.onmessage?.({ data: frame1 } as MessageEvent));
    return waitFor(() => expect(draw).toHaveBeenCalledTimes(1));
  });

  it("shows the picture at its full size when asked, with the browser's own scaling taken out", () => {
    vi.stubGlobal("devicePixelRatio", 2);
    open();
    fireEvent.change(screen.getByLabelText("Size"), { target: { value: "full" } });
    expect(canvasOf().style.width).toBe("400px");
    fireEvent.change(screen.getByLabelText("Size"), { target: { value: "fit" } });
    expect(canvasOf().style.width).toBe("");
  });

  it("copies the computer's clipboard on request, and never shows what it did not ask for", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText, readText: vi.fn() } });
    const ws = open();
    act(() => ws.onmessage?.({ data: new Uint8Array([TYPE_CLIP, ...enc.encode("unasked")]).buffer } as MessageEvent));
    expect(writeText).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "Copy from the computer" }));
    expect(sentTypes(ws).at(-1)).toEqual({ type: TYPE_VIEWER, body: '{"clipGet":true}' });
    act(() => ws.onmessage?.({ data: new Uint8Array([TYPE_CLIP, ...enc.encode("secret text")]).buffer } as MessageEvent));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith("secret text"));
    await waitFor(() => expect(screen.getByText(/Copied 11 characters/)).toBeInTheDocument());
    expect(screen.getByLabelText("Text from the computer's clipboard")).toHaveValue("secret text");
  });

  it("sends the technician's clipboard, within the size limit", async () => {
    const readText = vi.fn().mockResolvedValue("hello é");
    vi.stubGlobal("navigator", { clipboard: { readText, writeText: vi.fn() } });
    const ws = open();
    fireEvent.click(screen.getByRole("button", { name: "Paste to the computer" }));
    await waitFor(() => expect(sentTypes(ws).at(-1)?.type).toBe(TYPE_CLIPSET));
    expect(sentTypes(ws).at(-1)?.body).toBe("hello é");
    readText.mockResolvedValue("x".repeat(256 * 1024 + 1));
    fireEvent.click(screen.getByRole("button", { name: "Paste to the computer" }));
    await waitFor(() => expect(screen.getByText(/larger than 256 KB/)).toBeInTheDocument());
    readText.mockRejectedValue(new Error("denied"));
    fireEvent.click(screen.getByRole("button", { name: "Paste to the computer" }));
    await waitFor(() => expect(screen.getByText(/did not let this page read/)).toBeInTheDocument());
  });

  it("turns the clipboard and files off when the user did", () => {
    const ws = open();
    act(() => ws.onmessage?.({ data: json(TYPE_CONTROL, { secure: false, paused: false, clipboard: false, files: false }) } as MessageEvent));
    expect(screen.getByRole("button", { name: "Send a file" })).toBeDisabled();
    expect(screen.getByText("The user has switched the clipboard off.")).toBeInTheDocument();
    expect(screen.getByText("The user has switched files off.")).toBeInTheDocument();
  });

  it("says when a computer has no clipboard or files", () => {
    open({ clipboard: false, files: false });
    expect(screen.getByText("Clipboard is not available on this computer.")).toBeInTheDocument();
    expect(screen.getByText("Files are not available on this computer.")).toBeInTheDocument();
  });

  it("sends a file in chunks, and shows the computer's answer", async () => {
    const ws = open();
    const file = new File([new Uint8Array(70 * 1024)], "report.pdf");
    fireEvent.change(screen.getByLabelText("Choose files to send"), { target: { files: [file] } });
    await waitFor(() => expect(sentTypes(ws).filter((m) => m.type === TYPE_FILE)).toHaveLength(4)); // begin, two chunks, end
    const ops = ws.sent.filter((m) => m[0] === TYPE_FILE).map((m) => m[1]);
    expect(ops).toEqual([1, 2, 2, 3]);
    expect(new DataView(ws.sent.filter((m) => m[0] === TYPE_FILE)[1]!.buffer).getUint32(2)).toBe(1);
    expect(ws.sent.filter((m) => m[0] === TYPE_FILE)[1]!.length).toBe(6 + 64 * 1024);
    await waitFor(() => expect(screen.getByText(/Sent. Waiting for the computer/)).toBeInTheDocument());
    act(() => ws.onmessage?.({ data: json(TYPE_FILEACK, { id: 1, state: "saved", path: "C:\\x\\report.pdf" }) } as MessageEvent));
    expect(screen.getByText(/Saved on the computer/)).toBeInTheDocument();
  });

  it("does not send a name with a path or a file over the limit, and shows a refusal", async () => {
    const ws = open();
    fireEvent.change(screen.getByLabelText("Choose files to send"), { target: { files: [new File(["x"], "..x:y")] } });
    await waitFor(() => expect(screen.getByText(/character that is not allowed/)).toBeInTheDocument());
    const big = new File(["x"], "big.bin");
    Object.defineProperty(big, "size", { value: 101 * 1024 * 1024 });
    fireEvent.change(screen.getByLabelText("Choose files to send"), { target: { files: [big] } });
    await waitFor(() => expect(screen.getByText(/larger than 100 MB/)).toBeInTheDocument());
    expect(ws.sent.filter((m) => m[0] === TYPE_FILE)).toHaveLength(0);
    // The user switches files off while a file is going: the runner refuses it and the viewer stops.
    fireEvent.change(screen.getByLabelText("Choose files to send"), { target: { files: [new File([new Uint8Array(200 * 1024)], "a.bin")] } });
    await waitFor(() => expect(ws.sent.some((m) => m[0] === TYPE_FILE && m[1] === 1)).toBe(true));
    act(() => ws.onmessage?.({ data: json(TYPE_FILEACK, { id: 3, state: "refused", detail: "The user stopped files." }) } as MessageEvent));
    expect(screen.getByText(/The user stopped files/)).toBeInTheDocument();
  });

  it("offers MeshAgent and asks the computer to switch", () => {
    const ws = open({ engines: ["meshagent"] });
    fireEvent.click(screen.getByRole("button", { name: "Try MeshAgent" }));
    expect(sentTypes(ws).at(-1)).toEqual({ type: TYPE_VIEWER, body: '{"switch":"meshagent"}' });
    expect(screen.getByText("Switching to MeshAgent…")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Try MeshAgent" })).not.toBeInTheDocument();
  });

  it("offers no switch when the computer names no other engine", () => {
    open();
    expect(screen.queryByRole("button", { name: "Try MeshAgent" })).not.toBeInTheDocument();
  });

  it("says why the connection ended and reconnects on request", async () => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    act(() => FakeSocket.all[0]!.onclose?.({ reason: "the session ended" } as CloseEvent));
    expect(screen.getByRole("status")).toHaveTextContent("the session ended");
    fireEvent.click(screen.getByRole("button", { name: "Reconnect" }));
    await waitFor(() => expect(FakeSocket.all).toHaveLength(2));
  });

  it("re-fits when the computer re-sends Hello with a new resolution mid-session (ADR-0145 B2)", async () => {
    render(<DirectViewer session={session} onClose={() => {}} />);
    const ws = FakeSocket.all[0]!;
    act(() => ws.onopen?.());
    act(() => ws.onmessage?.({ data: json(TYPE_HELLO, { v: 1, input: true, monitors: [{ id: 0, x: 0, y: 0, w: 800, h: 600, primary: true }] }) } as MessageEvent));
    const canvas = screen.getByLabelText(/The computer's screen/) as HTMLCanvasElement;
    await waitFor(() => expect(canvas.width).toBe(800));
    // The user changed their resolution: a new Hello arrives on the same socket and the canvas follows it.
    act(() => ws.onmessage?.({ data: json(TYPE_HELLO, { v: 1, input: true, monitors: [{ id: 0, x: 0, y: 0, w: 1920, h: 1080, primary: true }] }) } as MessageEvent));
    await waitFor(() => expect(canvas.width).toBe(1920));
    expect(canvas.height).toBe(1080);
  });

  it("renders as a standalone page, opening the session named in the URL (ADR-0145 B1)", () => {
    render(
      <MemoryRouter initialEntries={["/quickassist/sessions/s9/screen?name=BACK-OFFICE"]}>
        <Routes>
          <Route path="/quickassist/sessions/:id/screen" element={<DirectScreenPage />} />
        </Routes>
      </MemoryRouter>,
    );
    const ws = FakeSocket.all[0]!;
    expect(ws.url).toMatch(/\/quickassist\/sessions\/s9\/direct$/);
    expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("BACK-OFFICE");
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
