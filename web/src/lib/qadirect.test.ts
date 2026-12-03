import { describe, expect, it } from "vitest";
import { decode, encodeInput, encodeViewer, TYPE_INPUT, TYPE_VIEWER } from "./qadirect";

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
