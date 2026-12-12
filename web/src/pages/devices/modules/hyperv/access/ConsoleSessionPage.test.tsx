import { act, cleanup, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { MemoryRouter, Route, Routes } from "react-router";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { installFakeApi, ok } from "../../../../../test/fakeApi";
import type { GuacTunnel } from "../../../../../remote/guac/tunnel";
import { openPathWindow } from "../../../sessionWindow";
import { CLOSE_REASONS, LIMITS } from "./contract.gen";
import { ConsoleSessionPage } from "./ConsoleSessionPage";
import { readNoTemp } from "./tempAccount";
import { viewerPath } from "./viewerLink";

// guacamole-common-js draws on a canvas, which jsdom does not have. The fakes record what the page asks of the client.
const fake = vi.hoisted(() => {
  const state = {
    client: null as null | FakeClient,
    keyboard: null as null | { element: unknown; onkeydown: ((k: number) => boolean | void) | null; onkeyup: ((k: number) => void) | null },
    mouse: null as null | { handler: ((e: { state: unknown }) => void) | null },
    scales: [] as number[],
  };
  class FakeDisplay {
    el = document.createElement("div");
    w = 1024;
    h = 768;
    onresize: ((w: number, h: number) => void) | null = null;
    getElement() {
      return this.el;
    }
    getWidth() {
      return this.w;
    }
    getHeight() {
      return this.h;
    }
    scale(s: number) {
      state.scales.push(s);
    }
  }
  class FakeClient {
    display = new FakeDisplay();
    keys: [number, number][] = [];
    mouseStates: unknown[] = [];
    sizes: [number, number][] = [];
    connectedWith: string | undefined;
    disconnected = false;
    onstatechange: ((s: number) => void) | null = null;
    onerror: ((s: { code: number }) => void) | null = null;
    constructor(public tunnel: unknown) {
      state.client = this;
    }
    connect(data?: string) {
      this.connectedWith = data;
    }
    disconnect() {
      this.disconnected = true;
    }
    getDisplay() {
      return this.display;
    }
    sendKeyEvent(pressed: number, keysym: number) {
      this.keys.push([pressed, keysym]);
    }
    sendMouseState(s: unknown, scaled?: boolean) {
      this.mouseStates.push([s, scaled]);
    }
    sendSize(width: number, height: number) {
      this.sizes.push([width, height]);
    }
  }
  class FakeMouse {
    constructor() {
      state.mouse = { handler: null };
    }
    onEach(_types: string[], h: (e: { state: unknown }) => void) {
      state.mouse!.handler = h;
    }
  }
  class FakeKeyboard {
    onkeydown: ((k: number) => boolean | void) | null = null;
    onkeyup: ((k: number) => void) | null = null;
    constructor(element: unknown) {
      state.keyboard = this as unknown as NonNullable<typeof state.keyboard>;
      (this as unknown as { element: unknown }).element = element;
    }
    reset() {}
  }
  return { state, Guacamole: { Client: FakeClient, Mouse: FakeMouse, Keyboard: FakeKeyboard, Display: FakeDisplay, Parser: class {} } };
});
vi.mock("guacamole-common-js", () => ({ default: fake.Guacamole }));

class FakeTunnel implements GuacTunnel {
  state = 0;
  oninstruction = null;
  onstatechange = null;
  onerror = null;
  onclose: GuacTunnel["onclose"] = null;
  connect() {}
  disconnect() {}
  sendMessage() {}
  isConnected() {
    return this.state === 1;
  }
}

const session = {
  sessionId: "11111111-2222-3333-4444-555555555555",
  streamPath: "/api/v1/hyperv/relay/11111111-2222-3333-4444-555555555555/stream",
  ticket: "tick-et",
  kind: "console" as const,
  deviceId: "d1",
  vmId: "vm-1",
  vmName: "hv-win-a",
  hostName: "HV1",
  account: "Administrator",
};

function open(overrides: Partial<typeof session & { endsAt: string }> = {}, tunnel = new FakeTunnel()) {
  const link = viewerPath({ ...session, ...overrides });
  window.history.replaceState(null, "", link);
  render(
    <MemoryRouter initialEntries={[link.replace(/#.*/, "")]}>
      <Routes>
        <Route path="/hyperv/sessions/:sessionId" element={<ConsoleSessionPage tunnelFactory={() => tunnel} />} />
      </Routes>
    </MemoryRouter>,
  );
  return tunnel;
}

/** The viewer reaches its connected state. */
function connected() {
  act(() => fake.state.client?.onstatechange?.(3));
}

beforeEach(() => {
  fake.state.client = null;
  fake.state.scales.length = 0;
});
afterEach(() => {
  vi.useRealTimers();
  window.history.replaceState(null, "", "/");
});

describe("the Hyper-V session page", () => {
  it("connects with the ticket, removes it from the address, and names the machine, host and account", async () => {
    open();
    expect(fake.state.client?.connectedWith).toBe("tick-et");
    expect(window.location.hash).toBe("");
    expect(screen.getByText("Connecting to hv-win-a…")).toBeInTheDocument();
    connected();
    await waitFor(() => expect(screen.getByRole("heading", { level: 1 })).toHaveTextContent("Connected to hv-win-a on HV1 as Administrator"));
  });

  it("holds no credential: the link carries only the ticket and names", () => {
    const link = viewerPath(session);
    expect(link).not.toMatch(/password|secret|credential/i);
    expect(link.split("#")[1]).toBe("ticket=tick-et");
  });

  it("refuses a stream path that is not the relay's, so a link cannot send the ticket elsewhere", () => {
    window.history.replaceState(null, "", "/x");
    open({ streamPath: "https://evil.example/api/v1/hyperv/relay/x/stream" });
    expect(fake.state.client).toBeNull();
    expect(screen.getByText("This session link has been used")).toBeInTheDocument();
  });

  it("forwards keys while the display has focus, and presses Ctrl+Alt+Del on the button", async () => {
    const user = userEvent.setup();
    open();
    connected();
    const kb = fake.state.keyboard!;
    expect(kb.onkeydown?.(0x61)).toBe(false);
    kb.onkeyup?.(0x61);
    expect(fake.state.client?.keys).toEqual([
      [1, 0x61],
      [0, 0x61],
    ]);
    // The keyboard listens on the display box, not the document, so the text box beside it is not captured.
    expect((kb as unknown as { element: HTMLElement }).element).toBe(screen.getByRole("application"));
    fake.state.client!.keys.length = 0;
    await user.click(screen.getByRole("button", { name: /Ctrl\+Alt\+Del/ }));
    expect(fake.state.client?.keys).toEqual([
      [1, 0xffe3],
      [1, 0xffe9],
      [1, 0xffff],
      [0, 0xffff],
      [0, 0xffe9],
      [0, 0xffe3],
    ]);
  });

  it("sends the pointer with the display scale applied", () => {
    open();
    connected();
    const state = { x: 5, y: 6 };
    fake.state.mouse?.handler?.({ state });
    expect(fake.state.client?.mouseStates).toEqual([[state, true]]);
  });

  it("scales the display to the window, and shows it at 100% when asked", async () => {
    const user = userEvent.setup();
    const box = HTMLElement.prototype;
    const w = vi.spyOn(box, "clientWidth", "get").mockReturnValue(512);
    const h = vi.spyOn(box, "clientHeight", "get").mockReturnValue(768);
    try {
      open();
      connected();
      // 1024x768 in a 512x768 box: the width decides.
      await waitFor(() => expect(fake.state.scales.at(-1)).toBe(0.5));
      await user.click(screen.getByRole("button", { name: /Fit/ }));
      expect(fake.state.scales.at(-1)).toBe(1);
      await user.click(screen.getByRole("button", { name: /100%/ }));
      expect(fake.state.scales.at(-1)).toBe(0.5);
      act(() => fake.state.client?.display.onresize?.(2048, 768));
      expect(fake.state.scales.at(-1)).toBe(0.5);
    } finally {
      w.mockRestore();
      h.mockRestore();
    }
  });

  it("types text as key presses, then clears and closes the box", async () => {
    const user = userEvent.setup();
    open();
    connected();
    await user.click(screen.getByRole("button", { name: /Type text/ }));
    await user.type(screen.getByLabelText("Text to type into the virtual machine"), "aé");
    expect(screen.getByText(/2 of 4,000 characters/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Type" }));
    await waitFor(() =>
      expect(fake.state.client?.keys).toEqual([
        [1, 0x61],
        [0, 0x61],
        [1, 0xe9],
        [0, 0xe9],
      ]),
    );
    expect(screen.queryByLabelText("Text to type into the virtual machine")).not.toBeInTheDocument();
  });

  it("will not type more than the limit", async () => {
    const user = userEvent.setup();
    open();
    connected();
    await user.click(screen.getByRole("button", { name: /Type text/ }));
    const box = screen.getByLabelText("Text to type into the virtual machine");
    await user.click(box);
    await user.paste("x".repeat(LIMITS.typeTextCharacters));
    const type = screen.getByRole("button", { name: "Type" });
    expect(type).toBeEnabled();
    await user.paste("y");
    expect(type).toBeDisabled();
    expect(screen.getByText(/4,001 of 4,000 characters\. Shorten it/)).toBeInTheDocument();
    expect(fake.state.client?.keys).toEqual([]);
  });

  it("says in plain English what each close code means", () => {
    for (const r of CLOSE_REASONS) {
      const tunnel = open();
      act(() => tunnel.onclose?.(r.ws, ""));
      expect(screen.getByRole("alert")).toHaveTextContent(r.text);
      document.body.innerHTML = "";
    }
  });

  it("explains an abnormal close before and after the session started", () => {
    let tunnel = open();
    act(() => tunnel.onclose?.(1006, ""));
    expect(screen.getByRole("alert")).toHaveTextContent("one-time link may have expired");
    document.body.innerHTML = "";
    tunnel = open();
    connected();
    act(() => tunnel.onclose?.(1006, ""));
    expect(screen.getByRole("alert")).toHaveTextContent("The connection was lost.");
  });

  it("says the host's refusal in its own sentence, and remembers that the host cannot make a temporary account", () => {
    window.localStorage.clear();
    const tunnel = open();
    act(() => tunnel.onclose?.(1008, "account_denied_network"));
    expect(screen.getByRole("alert")).toHaveTextContent("stops local accounts from signing in over the network");
    expect(readNoTemp("d1")).toBe("account_denied_network");
    document.body.innerHTML = "";
    // Another refusal is said too, and is not remembered; a text that is no refusal is a plain lost session.
    window.localStorage.clear();
    const t2 = open();
    act(() => t2.onclose?.(1008, "host_auth_failed"));
    expect(screen.getByRole("alert")).toHaveTextContent("did not accept that account");
    expect(readNoTemp("d1")).toBeNull();
    document.body.innerHTML = "";
    const t3 = open();
    act(() => t3.onclose?.(1008, "something else"));
    expect(screen.getByRole("alert")).toHaveTextContent("could not be reached");
  });

  it("never opens a session by itself: a new one needs the account and the step-up, so it comes from the console", async () => {
    const server = installFakeApi({});
    const first = open();
    connected();
    act(() => first.onclose?.(4002, ""));
    expect(await screen.findByRole("alert")).toHaveTextContent("nothing was typed or clicked");
    expect(screen.getByRole("alert")).toHaveTextContent("Open the virtual machine again from its menu");
    await new Promise((r) => setTimeout(r, 50));
    expect(server.calls).toHaveLength(0);
    expect(screen.queryByRole("button", { name: "Reconnect" })).not.toBeInTheDocument();
  });

  it("says nothing about opening again once the sign-in or the account has ended (the contract's noReconnectReasons)", () => {
    for (const ws of [4005, 4006]) {
      const tunnel = open();
      act(() => tunnel.onclose?.(ws, ""));
      expect(screen.getByRole("alert")).not.toHaveTextContent("Open the virtual machine again");
      document.body.innerHTML = "";
    }
  });

  it("warns two minutes before the longest allowed time", async () => {
    vi.useFakeTimers({ now: new Date("2026-12-06T10:00:00Z"), toFake: ["Date", "setInterval", "clearInterval"] });
    open({ endsAt: "2026-12-06T10:03:00Z" });
    connected();
    expect(screen.queryByText("This session is about to end")).not.toBeInTheDocument();
    act(() => vi.advanceTimersByTime(65_000));
    expect(screen.getByText("This session is about to end")).toBeInTheDocument();
    expect(screen.getByText(/1 min 55 s/)).toBeInTheDocument();
  });
});

describe("the session window", () => {
  const popup = { closed: false, focus: vi.fn(), location: { pathname: "", search: "", hash: "", assign: vi.fn() } };
  beforeEach(() => {
    popup.focus.mockClear();
    popup.location.assign.mockClear();
  });

  it("opens a console in a window of its own, named after the session, and brings it forward the second time", () => {
    const opener = vi.fn<typeof window.open>(() => popup as unknown as Window);
    vi.stubGlobal("open", opener);
    const path = viewerPath(session);
    expect(openPathWindow(session.sessionId, path)).toBe(true);
    expect(opener.mock.calls[0]?.slice(0, 2)).toEqual([path, `easyrmm-session-${session.sessionId}`]);
    expect(opener.mock.calls[0]?.[2]).toMatch(/^popup=yes,width=\d+,height=\d+/);

    popup.location.pathname = new URL(path, "http://x").pathname;
    popup.location.search = new URL(path, "http://x").search;
    popup.location.hash = "";
    expect(openPathWindow(session.sessionId, path.replace(/#.*/, ""))).toBe(true);
    expect(opener).toHaveBeenCalledTimes(1);
    expect(popup.location.assign).not.toHaveBeenCalled();
    expect(popup.focus).toHaveBeenCalled();
  });

  it("returns false when the browser blocks the window", () => {
    vi.stubGlobal("open", vi.fn(() => null));
    expect(openPathWindow("blocked-" + session.sessionId, "/hyperv/sessions/x")).toBe(false);
  });

  it("closes its own window on End when it was opened as a pop-out", async () => {
    const user = userEvent.setup();
    const close = vi.spyOn(window, "close").mockImplementation(() => undefined);
    const name = Object.getOwnPropertyDescriptor(window, "name");
    window.name = "easyrmm-session-x";
    try {
      open();
      connected();
      await user.click(screen.getByRole("button", { name: /End/ }));
      expect(close).toHaveBeenCalled();
    } finally {
      window.name = "";
      if (name) Object.defineProperty(window, "name", name);
      close.mockRestore();
    }
  });
});

describe("the console's mode, size and place in the window", () => {
  const launchedSession = { sessionId: session.sessionId, streamPath: session.streamPath, ticket: "tick-et" };
  function openLaunched(kind: "console" | "guest_rdp", mode?: "enhanced" | "basic", fellBack = false) {
    const url = `/hyperv/sessions/${session.sessionId}?kind=${kind}&device=d1&vmId=vm-1&vm=hv-win-a&host=HV1`;
    render(
      <MemoryRouter initialEntries={[url]}>
        <Routes>
          <Route path="/hyperv/sessions/:sessionId" element={<ConsoleSessionPage tunnelFactory={() => new FakeTunnel()} launched={{ ...launchedSession, mode }} fellBack={fellBack} />} />
        </Routes>
      </MemoryRouter>,
    );
  }

  it("says which session it is: enhanced, or basic (and that the enhanced one could not start, when it fell back)", () => {
    openLaunched("console", "enhanced");
    expect(screen.getByText(/Enhanced session: the display has the window's size/)).toBeInTheDocument();
  });
  it("says basic, with the fallback reason", () => {
    openLaunched("console", "basic", true);
    expect(screen.getByText(/Basic session: the display has the virtual machine's own size \(the enhanced session could not start\)/)).toBeInTheDocument();
  });
  it("names no mode for a remote desktop session", () => {
    openLaunched("guest_rdp");
    expect(screen.queryByText(/Enhanced session|Basic session/)).toBeNull();
  });

  it("centres the display in the window, so a 4:3 console never sits at the left with a band beside it", () => {
    openLaunched("console", "basic");
    const el = fake.state.client!.display.el;
    expect(el.style.margin).toBe("auto");
    expect(screen.getByRole("application").className).toContain("flex");
  });

  it("does not ask a console for another display size (a console's size is not the viewer's to change), but does ask a remote desktop session", () => {
    const w = vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(1600);
    const h = vi.spyOn(HTMLElement.prototype, "clientHeight", "get").mockReturnValue(900);
    try {
      openLaunched("console", "enhanced");
      connected();
      expect(fake.state.client!.sizes).toEqual([]);
    } finally {
      cleanup();
    }
    try {
      fake.state.client = null;
      openLaunched("guest_rdp");
      connected();
      expect(fake.state.client!.sizes).toEqual([[1600, 900]]);
    } finally {
      w.mockRestore();
      h.mockRestore();
    }
  });
});
