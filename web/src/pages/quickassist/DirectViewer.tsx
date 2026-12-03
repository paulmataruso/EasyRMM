import { useCallback, useEffect, useRef, useState, type KeyboardEvent, type MouseEvent, type WheelEvent } from "react";
import type { QuickAssistSession } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { Button, SelectField } from "../../components/ui";
import { decode, encodeInput, encodeViewer, SUBPROTOCOL, type Hello, type Input } from "../../lib/qadirect";

/** JPEG quality the technician picks: faster on a slow link, sharper on a good one. */
const QUALITY = [
  { value: 40, label: "Fast" },
  { value: 60, label: "Balanced" },
  { value: 85, label: "Sharp" },
];

type Status = "connecting" | "waiting" | "live" | "closed";

/**
 * The screen of a Quick Assist session that uses the Direct engine (ADR-0095): the computer's picture arrives as JPEG
 * rectangles over a WebSocket and is drawn on a canvas; the technician's mouse and keyboard go back the same way. It
 * cannot show or control Windows security prompts or the lock screen, which it says when the computer shows one.
 */
export function DirectViewer({ session, onClose }: { session: QuickAssistSession; onClose: () => void }) {
  const canvas = useRef<HTMLCanvasElement>(null);
  const socket = useRef<WebSocket | null>(null);
  const [status, setStatus] = useState<Status>("connecting");
  const [closedWhy, setClosedWhy] = useState("");
  const [hello, setHello] = useState<Hello | null>(null);
  const [monitor, setMonitor] = useState(0);
  const [secure, setSecure] = useState(false);
  const [quality, setQuality] = useState(60);
  const [firstMs, setFirstMs] = useState<number | null>(null);
  const [attempt, setAttempt] = useState(0);
  const monitorRef = useRef(0);
  monitorRef.current = monitor;
  const qualityRef = useRef(60);
  qualityRef.current = quality;

  const send = useCallback((data: Uint8Array<ArrayBuffer>) => {
    const ws = socket.current;
    if (ws && ws.readyState === WebSocket.OPEN) ws.send(data);
  }, []);

  useEffect(() => {
    const scheme = window.location.protocol === "https:" ? "wss:" : "ws:";
    const ws = new WebSocket(`${scheme}//${window.location.host}/api/v1/quickassist/sessions/${session.id}/direct`, SUBPROTOCOL);
    ws.binaryType = "arraybuffer";
    socket.current = ws;
    const opened = performance.now();
    let first = true;
    let drawing: Promise<void> = Promise.resolve();
    setStatus("connecting");
    setClosedWhy("");
    setFirstMs(null);
    ws.onopen = () => {
      setStatus("waiting");
      ws.send(encodeViewer({ quality: qualityRef.current }));
    };
    ws.onmessage = (ev: MessageEvent<ArrayBuffer>) => {
      const m = decode(ev.data);
      if (!m) return;
      if (m.type === "hello") {
        setHello(m.hello);
      } else if (m.type === "control") {
        setSecure(m.control.secure);
      } else if (m.frame.monitor === monitorRef.current) {
        const f = m.frame;
        // Pictures are drawn in the order they arrived, though each takes a moment to decode.
        drawing = drawing.then(async () => {
          const c = canvas.current;
          if (!c) return;
          const bmp = await createImageBitmap(new Blob([f.data.slice()], { type: "image/jpeg" }));
          c.getContext("2d")?.drawImage(bmp, f.x, f.y);
          bmp.close();
          if (first) {
            first = false;
            setStatus("live");
            setFirstMs(Math.round(performance.now() - opened));
          }
        });
      }
    };
    ws.onclose = (ev) => {
      setStatus("closed");
      setClosedWhy(ev.reason || "The connection to the computer ended.");
    };
    return () => {
      ws.onclose = null;
      ws.close();
      socket.current = null;
    };
  }, [session.id, attempt]);

  const m = hello?.monitors[monitor];
  useEffect(() => {
    const c = canvas.current;
    if (c && m) {
      c.width = m.w;
      c.height = m.h;
    }
  }, [m]);

  const at = (e: MouseEvent) => {
    const c = canvas.current;
    if (!c) return { x: 0, y: 0 };
    const r = c.getBoundingClientRect();
    return { x: Math.round(((e.clientX - r.left) * c.width) / Math.max(1, r.width)), y: Math.round(((e.clientY - r.top) * c.height) / Math.max(1, r.height)) };
  };
  const lastMove = useRef(0);
  const pointer = (t: "mv" | "md" | "mu", e: MouseEvent) => {
    // Moves are sent at most about 100 a second: the server limits events, and more would not look smoother.
    if (t === "mv") {
      if (e.timeStamp - lastMove.current < 10) return;
      lastMove.current = e.timeStamp;
    }
    const i: Input = { t, m: monitor, ...at(e), ...(t === "mv" ? {} : { b: e.button }) };
    send(encodeInput(i));
  };
  const key = (t: "kd" | "ku", e: KeyboardEvent) => {
    e.preventDefault();
    if (e.repeat && t === "ku") return;
    send(encodeInput({ t, code: e.code }));
  };
  const wheel = (e: WheelEvent) => {
    send(encodeInput({ t: "wh", m: monitor, dx: Math.sign(e.deltaX) * 120, dy: Math.sign(e.deltaY) * 120 }));
  };

  const live = status === "live" || status === "waiting";
  return (
    <Dialog open onClose={onClose} title={`Screen of ${session.deviceName || "the computer"}`} size="xl">
      <div className="space-y-2 text-sm">
        <div className="flex flex-wrap items-end gap-3">
          <p className="text-muted" role="status">
            {status === "connecting" && "Connecting…"}
            {status === "waiting" && "Waiting for the computer's first picture…"}
            {status === "live" && `Live${firstMs !== null ? `. First picture after ${(firstMs / 1000).toFixed(1)} s.` : "."}`}
            {status === "closed" && closedWhy}
          </p>
          <div className="ml-auto flex items-end gap-2">
            {hello && hello.monitors.length > 1 && (
              <SelectField
                label="Screen"
                value={String(monitor)}
                onChange={(e) => {
                  setMonitor(Number(e.target.value));
                  send(encodeViewer({ refresh: true }));
                }}
              >
                {hello.monitors.map((x, i) => (
                  <option key={x.id} value={i}>
                    {x.primary ? "Main screen" : `Screen ${i + 1}`} ({x.w}x{x.h})
                  </option>
                ))}
              </SelectField>
            )}
            <SelectField
              label="Quality"
              value={String(quality)}
              onChange={(e) => {
                const q = Number(e.target.value);
                setQuality(q);
                send(encodeViewer({ quality: q, refresh: true }));
              }}
            >
              {QUALITY.map((q) => (
                <option key={q.value} value={q.value}>
                  {q.label}
                </option>
              ))}
            </SelectField>
            {status === "closed" && <Button onClick={() => setAttempt((n) => n + 1)}>Reconnect</Button>}
            <Button variant="secondary" onClick={onClose}>
              Close
            </Button>
          </div>
        </div>
        {secure && (
          <p role="alert" className="rounded-md border border-border bg-surface px-3 py-2">
            Windows is showing a security prompt or the lock screen. You cannot see or control it. Ask the user to click it.
          </p>
        )}
        <canvas
          ref={canvas}
          tabIndex={0}
          aria-label="The computer's screen. Click it to control the computer with your mouse and keyboard."
          className="max-h-[75vh] w-full rounded-md border border-border bg-black object-contain outline-none focus:ring-2 focus:ring-accent"
          style={{ aspectRatio: m ? `${m.w} / ${m.h}` : "16 / 9", cursor: live ? "default" : "not-allowed" }}
          onMouseMove={(e) => pointer("mv", e)}
          onMouseDown={(e) => {
            e.currentTarget.focus();
            pointer("md", e);
          }}
          onMouseUp={(e) => pointer("mu", e)}
          onContextMenu={(e) => e.preventDefault()}
          onWheel={wheel}
          onKeyDown={(e) => key("kd", e)}
          onKeyUp={(e) => key("ku", e)}
        />
        <p className="text-xs text-muted">Windows security prompts and the lock screen cannot be seen or controlled in a Quick Assist session; the user clicks those.</p>
      </div>
    </Dialog>
  );
}
