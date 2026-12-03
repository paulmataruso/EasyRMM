/**
 * The wire format of Quick Assist's Direct engine (ADR-0095), the viewer's copy of internal/qadirect. Every WebSocket
 * message is binary: a type byte, then the payload. The tests of both sides use the same bytes.
 */

export const SUBPROTOCOL = "easyrmm-qa-direct.v1";

export const TYPE_HELLO = 1;
export const TYPE_FRAME = 2;
export const TYPE_CONTROL = 3;
export const TYPE_CURSOR = 4;
export const TYPE_CLIP = 5;
export const TYPE_FILEACK = 6;
export const TYPE_INPUT = 16;
export const TYPE_VIEWER = 17;
export const TYPE_CLIPSET = 18;
export const TYPE_FILE = 19;

export const FILE_BEGIN = 1;
export const FILE_CHUNK = 2;
export const FILE_END = 3;
export const FILE_ABORT = 4;

/** The ceilings the relay and the runner enforce too (internal/qadirect). */
export const MAX_CLIP = 256 * 1024;
export const MAX_CHUNK = 64 * 1024;
export const MAX_FILE = 100 * 1024 * 1024;

const FRAME_HEADER = 11;

export interface Monitor {
  id: number;
  x: number;
  y: number;
  w: number;
  h: number;
  primary: boolean;
  /** Display scaling in percent (100, 125, 150); the picture is in physical pixels. */
  scale?: number;
}

export interface Hello {
  v: number;
  monitors: Monitor[];
  input: boolean;
  clipboard?: boolean;
  files?: boolean;
  /** The other engines this computer can switch the session to. */
  engines?: string[];
}

export interface Control {
  secure: boolean;
  paused: boolean;
  /** Whether the user allows the clipboard and files right now. */
  clipboard?: boolean;
  files?: boolean;
}

export interface FileStatus {
  id: number;
  state: "saved" | "refused" | "failed";
  detail?: string;
  path?: string;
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

export type Message =
  | { type: "hello"; hello: Hello }
  | { type: "frame"; frame: Frame }
  | { type: "control"; control: Control }
  | { type: "cursor"; shape: string }
  | { type: "clip"; text: string }
  | { type: "fileack"; status: FileStatus };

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
    case TYPE_CURSOR:
      return { type: "cursor", shape: (JSON.parse(text.decode(b.subarray(1))) as { shape: string }).shape };
    case TYPE_CLIP:
      return { type: "clip", text: text.decode(b.subarray(1)) };
    case TYPE_FILEACK:
      return { type: "fileack", status: JSON.parse(text.decode(b.subarray(1))) as FileStatus };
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

export function encodeViewer(v: { refresh?: boolean; pause?: boolean; quality?: number; monitor?: number; clipGet?: boolean; switch?: string }): Uint8Array<ArrayBuffer> {
  return json(TYPE_VIEWER, v);
}

/** Text for the user's clipboard. */
export function encodeClipSet(value: string): Uint8Array<ArrayBuffer> {
  const payload = enc.encode(value);
  const out = new Uint8Array(payload.length + 1);
  out[0] = TYPE_CLIPSET;
  out.set(payload, 1);
  return out;
}

export function utf8Length(s: string): number {
  return enc.encode(s).length;
}

function fileMsg(op: number, id: number, data?: Uint8Array): Uint8Array<ArrayBuffer> {
  const out = new Uint8Array(6 + (data?.length ?? 0));
  out[0] = TYPE_FILE;
  out[1] = op;
  new DataView(out.buffer).setUint32(2, id);
  if (data) out.set(data, 6);
  return out;
}

export function encodeFileBegin(id: number, name: string, size: number): Uint8Array<ArrayBuffer> {
  const payload = enc.encode(JSON.stringify({ id, name, size }));
  const out = new Uint8Array(payload.length + 2);
  out[0] = TYPE_FILE;
  out[1] = FILE_BEGIN;
  out.set(payload, 2);
  return out;
}

export const encodeFileChunk = (id: number, data: Uint8Array) => fileMsg(FILE_CHUNK, id, data);
export const encodeFileEnd = (id: number) => fileMsg(FILE_END, id);
export const encodeFileAbort = (id: number) => fileMsg(FILE_ABORT, id);

/** Says why a file name cannot be sent, or null: the same rules as the relay's and the runner's (qadirect.ValidName). */
export function fileNameProblem(name: string): string | null {
  if (name === "" || enc.encode(name).length > 120) return "The name is empty or too long.";
  if (/[/\\:*?"<>|]/.test(name) || name === "." || name === "..") return "The name has a character that is not allowed.";
  if (/[. ]$/.test(name) || name.startsWith(" ")) return "The name starts or ends with a space or ends with a dot.";
  if (/[\u0000-\u001f\u007f]/.test(name)) return "The name has a control character.";
  const stem = (name.split(".")[0] ?? "").toLowerCase();
  if (["con", "prn", "aux", "nul"].includes(stem) || /^(com|lpt)[0-9]$/.test(stem)) return "Windows does not allow this name.";
  return null;
}
