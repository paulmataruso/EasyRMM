import { afterEach, describe, expect, it, vi } from "vitest";
import { act, renderHook } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { ReactNode } from "react";
import { useSessionStream } from "./useSessionStream";

class FakeSocket {
  static last: FakeSocket | null = null;
  onopen: (() => void) | null = null;
  onmessage: (() => void) | null = null;
  onclose: (() => void) | null = null;
  constructor(public url: string) {
    FakeSocket.last = this;
  }
  close() {
    this.onclose?.();
  }
}

afterEach(() => vi.unstubAllGlobals());

describe("useSessionStream", () => {
  it("is connected while the socket is open, and asks the lists again on every message", () => {
    vi.stubGlobal("WebSocket", FakeSocket);
    const client = new QueryClient();
    const spy = vi.spyOn(client, "invalidateQueries");
    const wrapper = ({ children }: { children: ReactNode }) => <QueryClientProvider client={client}>{children}</QueryClientProvider>;
    const { result, unmount } = renderHook(() => useSessionStream("o1"), { wrapper });
    expect(result.current).toBe(false);
    expect(FakeSocket.last?.url).toMatch(/^wss?:\/\/.+\/api\/v1\/organizations\/o1\/quickassist\/stream$/);
    act(() => FakeSocket.last?.onopen?.());
    expect(result.current).toBe(true);
    spy.mockClear();
    act(() => FakeSocket.last?.onmessage?.());
    expect(spy).toHaveBeenCalledWith({ queryKey: ["quickassist"] });
    unmount();
  });
});
