import { describe, expect, it, vi } from "vitest";
import { SUBPROTOCOL_BROWSER } from "../../pages/devices/modules/hyperv/access/contract.gen";
import { encodeInstruction, RelayTunnel, TunnelState } from "./tunnel";

class FakeSocket {
  readyState = 0;
  sent: string[] = [];
  closedWith: number | null = null;
  onopen: (() => void) | null = null;
  onmessage: ((e: { data: unknown }) => void) | null = null;
  onclose: ((e: { code: number; reason: string }) => void) | null = null;
  onerror: (() => void) | null = null;
  constructor(
    public url: string,
    public protocol: string,
  ) {}
  send(data: string) {
    this.sent.push(data);
  }
  close(code: number) {
    this.closedWith = code;
  }
  open() {
    this.readyState = 1;
    this.onopen?.();
  }
}

function make() {
  let socket!: FakeSocket;
  const tunnel = new RelayTunnel("wss://rmm.example/api/v1/hyperv/relay/abc/stream", (u, p) => (socket = new FakeSocket(u, p)) as unknown as WebSocket);
  return { tunnel, socket: () => socket };
}

describe("the relay tunnel", () => {
  it("encodes instructions by character count", () => {
    expect(encodeInstruction(["key", 65, 1])).toBe("3.key,2.65,1.1;");
    expect(encodeInstruction(["size", "é€😀"])).toBe("4.size,3.é€😀;");
  });

  it("opens with the easyrmm-guac subprotocol and the ticket as a query value", () => {
    const { tunnel, socket } = make();
    const states: number[] = [];
    tunnel.onstatechange = (s) => states.push(s);
    tunnel.connect("a b/c");
    expect(socket().protocol).toBe(SUBPROTOCOL_BROWSER);
    expect(socket().url).toBe("wss://rmm.example/api/v1/hyperv/relay/abc/stream?ticket=a%20b%2Fc");
    socket().open();
    expect(states).toEqual([TunnelState.CONNECTING, TunnelState.OPEN]);
    expect(tunnel.isConnected()).toBe(true);
  });

  it("hands received instructions to the client, even when one arrives in pieces", () => {
    const { tunnel, socket } = make();
    const got: [string, string[]][] = [];
    tunnel.oninstruction = (op, args) => got.push([op, args]);
    tunnel.connect("t");
    socket().open();
    socket().onmessage?.({ data: "4.size,1.0,3.800,3.60" });
    socket().onmessage?.({ data: "0;4.sync,2.12;" });
    expect(got).toEqual([
      ["size", ["0", "800", "600"]],
      ["sync", ["12"]],
    ]);
  });

  it("sends only the opcodes a browser may send", () => {
    const { tunnel, socket } = make();
    tunnel.connect("t");
    tunnel.sendMessage("key", 65, 1); // not open yet
    socket().open();
    tunnel.sendMessage("key", 65, 1);
    tunnel.sendMessage("mouse", 10, 20, 1);
    tunnel.sendMessage("size", 800, 600);
    tunnel.sendMessage("clipboard", 0, "text/plain"); // only a guest RDP session may, through the server's own check
    tunnel.sendMessage("file", 0, "x", "y");
    tunnel.sendMessage("connect", "rdp");
    expect(socket().sent).toEqual(["3.key,2.65,1.1;", "5.mouse,2.10,2.20,1.1;", "4.size,3.800,3.600;"]);
  });

  it("reports the close code the server ended the stream with", () => {
    const { tunnel, socket } = make();
    const closed = vi.fn();
    tunnel.onclose = closed;
    tunnel.connect("t");
    socket().open();
    socket().onclose?.({ code: 4002, reason: "idle" });
    expect(closed).toHaveBeenCalledWith(4002, "idle");
    expect(tunnel.state).toBe(TunnelState.CLOSED);
  });

  it("closes normally when the viewer disconnects", () => {
    const { tunnel, socket } = make();
    tunnel.connect("t");
    tunnel.disconnect();
    expect(socket().closedWith).toBe(1000);
  });
});
