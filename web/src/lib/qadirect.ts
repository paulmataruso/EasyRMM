/**
 * The wire format of Quick Assist's Direct engine (ADR-0095), the viewer's copy of internal/qadirect. Every WebSocket
 * message is binary: a type byte, then the payload. The tests of both sides use the same bytes.
 */

export const SUBPROTOCOL = "easyrmm-qa-direct.v1";

export const TYPE_HELLO = 1;
export const TYPE_FRAME = 2;
export const TYPE_CONTROL = 3;
export const TYPE_INPUT = 16;
export const TYPE_VIEWER = 17;

const FRAME_HEADER = 11;

export interface Monitor {
  id: number;
  x: number;
  y: number;
  w: number;
  h: number;
  primary: boolean;
}

export interface Hello {
  v: number;
  monitors: Monitor[];
  input: boolean;
}

export interface Control {
  secure: boolean;
  paused: boolean;
}

export interface Frame {
  monitor: number;
  x: number;
  y: number;
  w: number;
  h: number;
  codec: number;
  data: Uint8Array;
}

export type Input =
  | { t: "mv" | "md" | "mu"; m: number; x: number; y: number; b?: number }
  | { t: "wh"; m: number; dx: number; dy: number }
  | { t: "kd" | "ku"; code: string };

export type Message = { type: "hello"; hello: Hello } | { type: "frame"; frame: Frame } | { type: "control"; control: Control };

const text = new TextDecoder();
const enc = new TextEncoder();

/** Reads a message from the computer; null for one this viewer does not know (it is ignored, not an error). */
export function decode(buf: ArrayBuffer): Message | null {
  const b = new Uint8Array(buf);
  if (b.length === 0) return null;
  switch (b[0]) {
    case TYPE_HELLO:
      return { type: "hello", hello: JSON.parse(text.decode(b.subarray(1))) as Hello };
    case TYPE_CONTROL:
      return { type: "control", control: JSON.parse(text.decode(b.subarray(1))) as Control };
    case TYPE_FRAME: {
      if (b.length <= FRAME_HEADER) return null;
      const v = new DataView(buf);
      return { type: "frame", frame: { monitor: b[1] ?? 0, x: v.getUint16(2), y: v.getUint16(4), w: v.getUint16(6), h: v.getUint16(8), codec: b[10] ?? 0, data: b.subarray(FRAME_HEADER) } };
    }
  }
  return null;
}

function json(type: number, body: unknown): Uint8Array<ArrayBuffer> {
  const payload = enc.encode(JSON.stringify(body));
  const out = new Uint8Array(payload.length + 1);
  out[0] = type;
  out.set(payload, 1);
  return out;
}

export function encodeInput(i: Input): Uint8Array<ArrayBuffer> {
  return json(TYPE_INPUT, i);
}

export function encodeViewer(v: { refresh?: boolean; pause?: boolean; quality?: number }): Uint8Array<ArrayBuffer> {
  return json(TYPE_VIEWER, v);
}
