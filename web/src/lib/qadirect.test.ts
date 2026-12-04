import { describe, expect, it } from "vitest";
import {
  decode,
  encodeClipSet,
  encodeFileAbort,
  encodeFileBegin,
  encodeFileChunk,
  encodeFileEnd,
  encodeInput,
  encodeViewer,
  fileNameProblem,
  TYPE_CLIPSET,
  TYPE_FILE,
  TYPE_INPUT,
  TYPE_VIEWER,
  utf8Length,
} from "./qadirect";

const buf = (bytes: number[]) => new Uint8Array(bytes).buffer;

describe("Direct wire format", () => {
  it("reads a frame the way the runner writes it (the same bytes as internal/qadirect's test)", () => {
    // type 2, monitor 1, x 10, y 20, w 640, h 480, codec 0, data ff d8 01
    const m = decode(buf([2, 1, 0, 10, 0, 20, 2, 128, 1, 224, 0, 0xff, 0xd8, 1]));
    expect(m).toMatchObject({ type: "frame", frame: { monitor: 1, x: 10, y: 20, w: 640, h: 480, codec: 0 } });
    expect(m?.type === "frame" && Array.from(m.frame.data)).toEqual([0xff, 0xd8, 1]);
  });

  it("reads the hello and the control message", () => {
    const hello = new TextEncoder().encode('{"v":1,"monitors":[{"id":0,"x":0,"y":0,"w":800,"h":600,"primary":true}],"input":true}');
    const m = decode(new Uint8Array([1, ...hello]).buffer);
    expect(m).toMatchObject({ type: "hello", hello: { v: 1, input: true } });
    const c = decode(new Uint8Array([3, ...new TextEncoder().encode('{"secure":true,"paused":false}')]).buffer);
    expect(c).toMatchObject({ type: "control", control: { secure: true } });
  });

  it("reads the cursor, the clipboard and a file answer", () => {
    const enc = new TextEncoder();
    expect(decode(new Uint8Array([4, ...enc.encode('{"shape":"text"}')]).buffer)).toEqual({ type: "cursor", shape: "text" });
    expect(decode(new Uint8Array([5, ...enc.encode("héllo")]).buffer)).toEqual({ type: "clip", text: "héllo" });
    expect(decode(new Uint8Array([6, ...enc.encode('{"id":2,"state":"saved"}')]).buffer)).toEqual({ type: "fileack", status: { id: 2, state: "saved" } });
  });

  it("writes the clipboard and file messages the way internal/qadirect reads them", () => {
    const c = encodeClipSet("hé");
    expect(c[0]).toBe(TYPE_CLIPSET);
    expect(new TextDecoder().decode(c.subarray(1))).toBe("hé");
    expect(utf8Length("hé")).toBe(3);
    const b = encodeFileBegin(7, "a.txt", 5);
    expect([b[0], b[1]]).toEqual([TYPE_FILE, 1]);
    expect(JSON.parse(new TextDecoder().decode(b.subarray(2)))).toEqual({ id: 7, name: "a.txt", size: 5 });
    const k = encodeFileChunk(7, new Uint8Array([1, 2, 3]));
    expect(Array.from(k)).toEqual([TYPE_FILE, 2, 0, 0, 0, 7, 1, 2, 3]);
    expect(Array.from(encodeFileEnd(7))).toEqual([TYPE_FILE, 3, 0, 0, 0, 7]);
    expect(Array.from(encodeFileAbort(7))).toEqual([TYPE_FILE, 4, 0, 0, 0, 7]);
    const v = encodeViewer({ monitor: 1, clipGet: true, switch: "meshagent" });
    expect(new TextDecoder().decode(v.subarray(1))).toBe('{"monitor":1,"clipGet":true,"switch":"meshagent"}');
  });

  it("refuses the file names the relay refuses", () => {
    for (const ok of ["report.pdf", "a b.txt", "Ünï.docx", "com10"]) expect(fileNameProblem(ok)).toBeNull();
    for (const bad of ["", ".", "..", "a/b", "a\\b", "C:x", "a*b", "x.", "x ", " x", "con", "NUL.txt", "com1", "LPT9.log", "a\u0000b", "a".repeat(121)])
      expect(fileNameProblem(bad), JSON.stringify(bad)).not.toBeNull();
  });

  it("ignores what it does not know", () => {
    expect(decode(buf([]))).toBeNull();
    expect(decode(buf([99, 1, 2]))).toBeNull();
    expect(decode(buf([2, 0, 0]))).toBeNull(); // a frame without a picture
  });

  it("writes input and viewer messages with their type bytes", () => {
    const i = encodeInput({ t: "kd", code: "KeyA" });
    expect(i[0]).toBe(TYPE_INPUT);
    expect(new TextDecoder().decode(i.subarray(1))).toBe('{"t":"kd","code":"KeyA"}');
    const v = encodeViewer({ refresh: true });
    expect(v[0]).toBe(TYPE_VIEWER);
    expect(new TextDecoder().decode(v.subarray(1))).toBe('{"refresh":true}');
  });
});
