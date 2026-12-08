import { useCallback, useEffect, useImperativeHandle, useRef, type Ref } from "react";
import Guacamole from "guacamole-common-js";
import { cx } from "../../components/ui";
import { closeInfo, type CloseInfo } from "./closeCodes";
import type { GuacTunnel } from "./tunnel";
import { keysymsFor, TYPE_TEXT_LIMIT } from "./typeText";

/** The Guacamole client's states that matter here. */
const CLIENT_CONNECTED = 3;

const KEY_CONTROL = 0xffe3;
const KEY_ALT = 0xffe9;
const KEY_DELETE = 0xffff;

/** The most the display is scaled up when it fits to the window, so a small screen is not blown up past recognition. */
const MAX_FIT_SCALE = 4;

export interface GuacViewerHandle {
  /** Presses Ctrl+Alt+Del in the virtual machine, which no browser lets a page capture from the keyboard. */
  ctrlAltDel: () => void;
  /** Types text into the virtual machine as key presses; at most the contract's limit. Resolves with the number typed. */
  typeText: (text: string) => Promise<number>;
  focus: () => void;
}

/**
 * The remote display and the input that goes to it. The tunnel is handed in (the relay's WebSocket in the console, a
 * fake in tests); the ticket is what its `connect` receives. Keys are captured only while the display has focus, so the
 * text boxes around it keep working. Pointer positions are corrected for the display's scale by the client library.
 */
export function GuacViewer({ tunnel, ticket, fit, onConnected, onClosed, ref, className }: {
  tunnel: GuacTunnel;
  ticket: string;
  /** Scale the display to the window (true) or show it at 100% and scroll (false). */
  fit: boolean;
  onConnected?: () => void;
  onClosed: (info: CloseInfo) => void;
  ref?: Ref<GuacViewerHandle>;
  className?: string;
}) {
  const box = useRef<HTMLDivElement>(null);
  const client = useRef<InstanceType<typeof Guacamole.Client> | null>(null);
  const fitRef = useRef(fit);
  fitRef.current = fit;
  const callbacks = useRef({ onConnected, onClosed });
  callbacks.current = { onConnected, onClosed };

  const rescale = useCallback(() => {
    const c = client.current;
    const el = box.current;
    if (!c || !el) return;
    const display = c.getDisplay();
    const w = display.getWidth();
    const h = display.getHeight();
    if (!fitRef.current || w === 0 || h === 0 || el.clientWidth === 0 || el.clientHeight === 0) {
      display.scale(1);
      return;
    }
    display.scale(Math.min(el.clientWidth / w, el.clientHeight / h, MAX_FIT_SCALE));
  }, []);

  useEffect(() => {
    const el = box.current;
    if (!el) return;
    const c = new Guacamole.Client(tunnel);
    client.current = c;
    const display = c.getDisplay();
    let opened = false;
    let finished = false;
    const finish = (info: CloseInfo) => {
      if (finished) return;
      finished = true;
      callbacks.current.onClosed(info);
    };

    const surface = display.getElement();
    surface.className = "guac-display";
    el.appendChild(surface);
    display.onresize = () => rescale();

    const mouse = new Guacamole.Mouse(surface);
    mouse.onEach(["mousedown", "mouseup", "mousemove"], (event) => c.sendMouseState(event.state, true));

    const keyboard = new Guacamole.Keyboard(el);
    keyboard.onkeydown = (keysym) => {
      c.sendKeyEvent(1, keysym);
      return false;
    };
    keyboard.onkeyup = (keysym) => c.sendKeyEvent(0, keysym);

    c.onstatechange = (state) => {
      if (state === CLIENT_CONNECTED && !opened) {
        opened = true;
        callbacks.current.onConnected?.();
        el.focus();
      }
    };
    // A status from guacd itself (the target refused, the remote display ended). The server follows it with a close code
    // of its own; the first of the two is shown.
    c.onerror = (status) => finish({ code: status.code, message: "The remote display reported an error and ended the session.", canRetry: true });
    tunnel.onclose = (code, reason) => finish(closeInfo(code, opened, reason));
    tunnel.onerror = () => undefined;

    c.connect(ticket);

    const observer = typeof ResizeObserver === "undefined" ? null : new ResizeObserver(() => rescale());
    observer?.observe(el);
    return () => {
      observer?.disconnect();
      keyboard.onkeydown = null;
      keyboard.onkeyup = null;
      keyboard.reset();
      finished = true;
      tunnel.onclose = null;
      c.onstatechange = null;
      c.onerror = null;
      c.disconnect();
      surface.remove();
      client.current = null;
    };
  }, [tunnel, ticket, rescale]);

  useEffect(() => rescale(), [fit, rescale]);

  useImperativeHandle(
    ref,
    () => ({
      ctrlAltDel() {
        const c = client.current;
        if (!c) return;
        const keys = [KEY_CONTROL, KEY_ALT, KEY_DELETE];
        for (const k of keys) c.sendKeyEvent(1, k);
        for (const k of [...keys].reverse()) c.sendKeyEvent(0, k);
      },
      async typeText(text) {
        const c = client.current;
        if (!c) return 0;
        const keys = keysymsFor(Array.from(text).slice(0, TYPE_TEXT_LIMIT).join(""));
        let typed = 0;
        for (const k of keys) {
          // The same client may have gone while a long text was typing.
          if (client.current !== c) break;
          c.sendKeyEvent(1, k);
          c.sendKeyEvent(0, k);
          typed++;
          if (typed % 64 === 0) await new Promise((r) => setTimeout(r, 0));
        }
        return typed;
      },
      focus: () => box.current?.focus(),
    }),
    [],
  );

  return (
    <div
      ref={box}
      tabIndex={0}
      role="application"
      aria-label="Remote display. Keys you press go to the virtual machine."
      className={cx("size-full overflow-auto bg-black outline-none focus-visible:ring-2 focus-visible:ring-accent focus-visible:ring-inset", className)}
    />
  );
}
