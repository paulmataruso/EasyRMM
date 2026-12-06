import Guacamole from "guacamole-common-js";
import { API_TICKET_QUERY, BROWSER_OPCODES, SUBPROTOCOL_BROWSER } from "../../pages/devices/modules/hyperv/access/contract.gen";

/** The tunnel states guacamole-common-js uses. */
export const TunnelState = { CONNECTING: 0, OPEN: 1, CLOSED: 2, UNSTABLE: 3 } as const;

/**
 * What the viewer needs of a tunnel: the shape guacamole-common-js's client drives (connect, disconnect, sendMessage and
 * the instruction callback) plus the close code of the WebSocket, which the stock tunnel throws away.
 */
export interface GuacTunnel {
  state: number;
  oninstruction: ((opcode: string, parameters: string[]) => void) | null;
  onstatechange: ((state: number) => void) | null;
  onerror: ((status: { code: number; message?: string }) => void) | null;
  /** Called once when the stream ends, with the WebSocket close code and reason text. */
  onclose: ((code: number, reason: string) => void) | null;
  connect(data?: string): void;
  disconnect(): void;
  sendMessage(...elements: (string | number)[]): void;
  isConnected(): boolean;
}

/** One Guacamole instruction: each element as length.value, joined by commas, ended by a semicolon. Lengths count characters, not bytes. */
export function encodeInstruction(elements: (string | number)[]): string {
  return elements.map((e) => `${Array.from(String(e)).length}.${e}`).join(",") + ";";
}

const allowed = new Set(BROWSER_OPCODES);

/**
 * The browser's end of the relay stream: a WebSocket with the `easyrmm-guac` subprotocol (the stock tunnel hard-codes
 * `guacamole`). The one-time ticket goes in the address as a query value. Only the opcodes the server lets a browser send
 * leave this tunnel; the server enforces the same list, so a stray one is dropped here instead of ending the session.
 */
export class RelayTunnel implements GuacTunnel {
  state: number = TunnelState.CLOSED;
  oninstruction: GuacTunnel["oninstruction"] = null;
  onstatechange: GuacTunnel["onstatechange"] = null;
  onerror: GuacTunnel["onerror"] = null;
  onclose: GuacTunnel["onclose"] = null;
  private socket: WebSocket | null = null;
  private readonly parser = new Guacamole.Parser();

  constructor(
    private readonly url: string,
    private readonly open: (url: string, protocol: string) => WebSocket = (u, p) => new WebSocket(u, p),
  ) {
    this.parser.oninstruction = (opcode, parameters) => this.oninstruction?.(opcode, parameters);
  }

  isConnected(): boolean {
    return this.state === TunnelState.OPEN || this.state === TunnelState.UNSTABLE;
  }

  private setState(state: number) {
    if (state === this.state) return;
    this.state = state;
    this.onstatechange?.(state);
  }

  connect(ticket = ""): void {
    this.setState(TunnelState.CONNECTING);
    const socket = this.open(`${this.url}${this.url.includes("?") ? "&" : "?"}ticket=${encodeURIComponent(ticket)}`, SUBPROTOCOL_BROWSER);
    this.socket = socket;
    socket.onopen = () => this.setState(TunnelState.OPEN);
    socket.onmessage = (event) => {
      if (typeof event.data === "string") this.parser.receive(event.data);
    };
    socket.onclose = (event) => {
      this.socket = null;
      this.setState(TunnelState.CLOSED);
      this.onclose?.(event.code, event.reason);
    };
    socket.onerror = () => this.onerror?.({ code: 0x0200, message: "The stream failed." });
  }

  disconnect(): void {
    // The close handler reports it; a close the viewer asked for is code 1000.
    this.socket?.close(1000);
  }

  sendMessage(...elements: (string | number)[]): void {
    if (!this.socket || this.socket.readyState !== 1 || !allowed.has(String(elements[0]))) return;
    this.socket.send(encodeInstruction(elements));
  }
}
