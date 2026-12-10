// What the packet capture tab shows (ADR-0107), apart from the components: the capture's states, how a request is
// built from the form, and how sharkd's answers are read (its packet rows, protocol tree and bytes).

import type { Tone } from "../../../components/ui";

export type CaptureState = "running" | "stopping" | "uploading" | "ready" | "failed";

export interface Capture {
  id: string;
  deviceId: string;
  interfaceId: string;
  interfaceName: string;
  filter: string;
  durationSeconds: number;
  maxBytes: number;
  snapLen: number;
  state: CaptureState;
  error?: string;
  receivedBytes: number;
  sizeBytes: number | null;
  sha256: string | null;
  packets: number | null;
  endedBy?: "" | "duration" | "size" | "stopped";
  createdBy: string;
  createdAt: string;
  finishedAt: string | null;
  expiresAt: string;
}

export interface CaptureInterface {
  id: string;
  name: string;
  description?: string;
  addresses?: string[];
  up: boolean;
}

export interface CaptureInterfaces {
  tool: "tcpdump" | "pktmon";
  present: boolean;
  interfaces: CaptureInterface[];
  updatedAt: string;
}

export const STATE_WORDS: Record<CaptureState, { label: string; tone: Tone }> = {
  running: { label: "Capturing", tone: "info" },
  stopping: { label: "Stopping", tone: "warn" },
  uploading: { label: "Uploading", tone: "info" },
  ready: { label: "Ready", tone: "ok" },
  failed: { label: "Failed", tone: "danger" },
};

export const ENDED_WORDS: Record<string, string> = {
  duration: "Reached its time limit",
  size: "Reached its size limit",
  stopped: "Stopped by a person",
};

/** True while the capture still changes by itself, so that the list keeps asking. */
export function isActive(s: CaptureState): boolean {
  return s === "running" || s === "stopping" || s === "uploading";
}

export const DURATIONS = [
  { value: 60, label: "1 minute" },
  { value: 300, label: "5 minutes" },
  { value: 900, label: "15 minutes" },
  { value: 1800, label: "30 minutes" },
  { value: 3600, label: "1 hour" },
];

const MIB = 1024 * 1024;
export const SIZES = [
  { value: 16 * MIB, label: "16 MiB" },
  { value: 64 * MIB, label: "64 MiB" },
  { value: 256 * MIB, label: "256 MiB" },
  { value: 512 * MIB, label: "512 MiB" },
  { value: 1024 * MIB, label: "1 GiB" },
];

export interface StartForm {
  interfaceId: string;
  host: string;
  port: string;
  protocol: "" | "tcp" | "udp" | "icmp";
  bpf: string;
  durationSeconds: number;
  maxBytes: number;
  headersOnly: boolean;
}

export const NEW_FORM: StartForm = { interfaceId: "", host: "", port: "", protocol: "", bpf: "", durationSeconds: 300, maxBytes: 256 * MIB, headersOnly: false };

/** The request body of a capture, from the form; what is left empty is left out. */
export function startBody(f: StartForm, platform: string): Record<string, unknown> {
  const body: Record<string, unknown> = { interfaceId: f.interfaceId, durationSeconds: f.durationSeconds, maxBytes: f.maxBytes, headersOnly: f.headersOnly };
  if (platform === "linux" && f.bpf.trim()) {
    body.bpf = f.bpf.trim();
    return body;
  }
  if (f.host.trim()) body.host = f.host.trim();
  if (f.port.trim()) body.port = Number(f.port);
  if (f.protocol) body.protocol = f.protocol;
  return body;
}

/** A problem with the form that can be told before asking the server, or null. */
export function formProblem(f: StartForm, platform: string): string | null {
  if (platform === "linux" && !f.interfaceId) return "Choose an interface.";
  if (f.port.trim() !== "" && !/^\d+$/.test(f.port.trim())) return "The port is a number from 1 to 65535.";
  if (f.port.trim() !== "" && (Number(f.port) < 1 || Number(f.port) > 65535)) return "The port is a number from 1 to 65535.";
  if (platform === "linux" && f.bpf.trim() && (f.host.trim() || f.port.trim() || f.protocol)) return "Use a capture filter or the host, port and protocol fields, not both.";
  if (platform === "windows" && f.host.trim() && !/^[0-9a-fA-F:.]+(\/\d{1,3})?$/.test(f.host.trim())) return "On Windows the host is an IP address or a network such as 10.0.0.0/24.";
  return null;
}

// --- sharkd's answers -------------------------------------------------------------------------------------------------

/** One row of the packet list: sharkd's "c" holds a text for each column. */
export interface PacketRow {
  c: string[];
  num: number;
  bg?: string;
  fg?: string;
}

/** A node of the protocol tree. h is [offset, length] of its bytes. */
export interface TreeNode {
  l: string;
  h?: number[];
  t?: string;
  f?: string;
  n?: TreeNode[];
}

export interface FrameDetail {
  tree: TreeNode[];
  bytes: string;
  fol?: [string, string][];
}

export interface CaptureStatus {
  frames: number;
  duration?: number;
  filename?: string;
  filesize?: number;
  columns?: string[];
}

/** The columns sharkd's default profile gives; newer sharkd also names them in its status. */
export const DEFAULT_COLUMNS = ["No.", "Time", "Source", "Destination", "Protocol", "Length", "Info"];

/** Bytes from sharkd's base64. */
export function decodeBase64(b64: string): Uint8Array {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export interface HexRow {
  offset: number;
  bytes: number[];
}

/** The bytes in rows of 16, as a hex pane shows them. */
export function hexRows(data: Uint8Array): HexRow[] {
  const rows: HexRow[] = [];
  for (let i = 0; i < data.length; i += 16) rows.push({ offset: i, bytes: Array.from(data.subarray(i, i + 16)) });
  return rows;
}

export function hexByte(b: number): string {
  return b.toString(16).padStart(2, "0");
}

/** The printable character of a byte, or a dot, as the ASCII column shows. */
export function asciiChar(b: number): string {
  return b >= 0x20 && b < 0x7f ? String.fromCharCode(b) : ".";
}

export function offsetText(n: number): string {
  return n.toString(16).padStart(4, "0");
}

/** True when byte index i is inside the node's range. */
export function inRange(i: number, range: number[] | undefined): boolean {
  return range !== undefined && range.length >= 2 && i >= (range[0] ?? 0) && i < (range[0] ?? 0) + (range[1] ?? 0);
}

/** The display filter a tree node stands for ("tcp.port == 80"), without the value's quoting, or null. */
export function nodeFilter(n: TreeNode): string | null {
  return n.f && /^[A-Za-z0-9_.]+( (==|!=|>|<|>=|<=|contains) .+)?$/.test(n.f) ? n.f : null;
}

/** The last word of an expression the person is typing, which completion looks up. */
export function lastToken(expr: string): string {
  const m = /([A-Za-z0-9_.]*)$/.exec(expr);
  return m?.[1] ?? "";
}

/** The text of a followed stream, from sharkd's base64 payload (bytes shown as Latin-1; a control byte as a dot). */
export function payloadText(b64: string): string {
  return Array.from(decodeBase64(b64), (b) => (b === 10 || b === 13 || b === 9 ? String.fromCharCode(b) : asciiChar(b))).join("");
}

export interface Followed {
  shost: string;
  sport: string;
  chost: string;
  cport: string;
  sbytes: number;
  cbytes: number;
  payloads: { n: number; d: string; s?: number }[];
}
