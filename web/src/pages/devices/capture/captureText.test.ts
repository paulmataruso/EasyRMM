import { describe, expect, it } from "vitest";
import {
  NEW_FORM,
  asciiChar,
  decodeBase64,
  formProblem,
  hexByte,
  hexRows,
  inRange,
  isActive,
  lastToken,
  nodeFilter,
  offsetText,
  payloadText,
  startBody,
  type StartForm,
} from "./captureText";

const form = (patch: Partial<StartForm>): StartForm => ({ ...NEW_FORM, interfaceId: "eth0", ...patch });

describe("the capture request", () => {
  it("leaves out what is empty", () => {
    expect(startBody(form({}), "linux")).toEqual({ interfaceId: "eth0", durationSeconds: 300, maxBytes: 256 * 1024 * 1024, headersOnly: false });
  });

  it("sends the simple fields, with the port as a number", () => {
    expect(startBody(form({ host: " 10.0.0.5 ", port: "443", protocol: "tcp" }), "windows")).toMatchObject({ host: "10.0.0.5", port: 443, protocol: "tcp" });
  });

  it("sends a raw filter alone on Linux", () => {
    const body = startBody(form({ bpf: " tcp port 80 ", host: "x" }), "linux");
    expect(body).toMatchObject({ bpf: "tcp port 80" });
    expect(body).not.toHaveProperty("host");
  });

  it("tells what is wrong before asking the server", () => {
    expect(formProblem(form({ interfaceId: "" }), "linux")).toMatch(/Choose an interface/);
    expect(formProblem(form({ interfaceId: "" }), "windows")).toBeNull();
    expect(formProblem(form({ port: "http" }), "linux")).toMatch(/port/);
    expect(formProblem(form({ port: "70000" }), "linux")).toMatch(/port/);
    expect(formProblem(form({ bpf: "tcp", port: "80" }), "linux")).toMatch(/not both/);
    expect(formProblem(form({ host: "example.com" }), "windows")).toMatch(/IP address/);
    expect(formProblem(form({ host: "10.0.0.0/24" }), "windows")).toBeNull();
    expect(formProblem(form({ host: "example.com", port: "443" }), "linux")).toBeNull();
  });

  it("knows which states still change", () => {
    expect(["running", "stopping", "uploading"].every((s) => isActive(s as never))).toBe(true);
    expect(isActive("ready")).toBe(false);
    expect(isActive("failed")).toBe(false);
  });
});

describe("sharkd's answers", () => {
  it("decodes base64 bytes and lays them out in rows of sixteen", () => {
    const data = decodeBase64(btoa("0123456789abcdefXYZ"));
    const rows = hexRows(data);
    expect(rows).toHaveLength(2);
    expect(rows[1]).toEqual({ offset: 16, bytes: [0x58, 0x59, 0x5a] });
    expect(hexByte(7)).toBe("07");
    expect(offsetText(255)).toBe("00ff");
    expect(asciiChar(0x41)).toBe("A");
    expect(asciiChar(0x0a)).toBe(".");
    expect(asciiChar(0xff)).toBe(".");
  });

  it("marks a field's bytes", () => {
    expect(inRange(14, [14, 20])).toBe(true);
    expect(inRange(33, [14, 20])).toBe(true);
    expect(inRange(34, [14, 20])).toBe(false);
    expect(inRange(13, [14, 20])).toBe(false);
    expect(inRange(0, undefined)).toBe(false);
  });

  it("offers a field as a filter only when it is one", () => {
    expect(nodeFilter({ l: "Source Port: 80", f: "tcp.srcport == 80" })).toBe("tcp.srcport == 80");
    expect(nodeFilter({ l: "x", f: "tcp" })).toBe("tcp");
    expect(nodeFilter({ l: "x", f: 'frame.time == "2023-11-14T22:13:20+0000"' })).toBe('frame.time == "2023-11-14T22:13:20+0000"');
    expect(nodeFilter({ l: "x", f: "a; rm -rf /" })).toBeNull();
    expect(nodeFilter({ l: "x" })).toBeNull();
  });

  it("finds the word to complete", () => {
    expect(lastToken("ip.addr == 1.2.3.4 && http.req")).toBe("http.req");
    expect(lastToken("tcp ")).toBe("");
  });

  it("shows a followed stream's bytes as text", () => {
    expect(payloadText(btoa("GET /\r\nHost: x\r\n\x00\xffend"))).toBe("GET /\r\nHost: x\r\n..end");
  });
});
