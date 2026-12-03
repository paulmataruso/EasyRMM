import { useCallback, useEffect, useRef, useState, type KeyboardEvent, type MouseEvent, type WheelEvent } from "react";
import type { QuickAssistSession } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { Button, SelectField } from "../../components/ui";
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
  MAX_CHUNK,
  MAX_CLIP,
  MAX_FILE,
  SUBPROTOCOL,
  utf8Length,
  type Control,
  type Hello,
  type Input,
} from "../../lib/qadirect";

/** JPEG quality the technician picks: faster on a slow link, sharper on a good one. */
const QUALITY = [
  { value: 40, label: "Fast" },
  { value: 60, label: "Balanced" },
  { value: 85, label: "Sharp" },
];

type Status = "connecting" | "waiting" | "live" | "closed";

interface Transfer {
  id: number;
  name: string;
  size: number;
  sent: number;
  state: "sending" | "waiting" | "saved" | "refused" | "failed";
  detail?: string;
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

function transferText(t: Transfer): string {
  switch (t.state) {
    case "sending":
      return `Sending… ${Math.round((t.sent * 100) / Math.max(1, t.size))}%`;
    case "waiting":
      return "Sent. Waiting for the computer.";
    case "saved":
      return "Saved on the computer, in the Downloads folder (EasyRMM Quick Assist).";
    default:
      return `Not sent. ${t.detail ?? ""}`.trim();
  }
}

/**
 * The screen of a Quick Assist session that uses the Direct engine (ADR-0095): the computer's picture arrives as JPEG
 * rectangles over a WebSocket and is drawn on a canvas; the technician's mouse and keyboard go back the same way, and
 * so do clipboard text and files while the user allows them. It cannot show or control Windows security prompts or the
 * lock screen, which it says when the computer shows one.
 */
export function DirectViewer({ session, onClose }: { session: QuickAssistSession; onClose: () => void }) {
  const canvas = useRef<HTMLCanvasElement>(null);
  const socket = useRef<WebSocket | null>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const [status, setStatus] = useState<Status>("connecting");
  const [closedWhy, setClosedWhy] = useState("");
  const [hello, setHello] = useState<Hello | null>(null);
  const [monitor, setMonitor] = useState(0);
  const [control, setControl] = useState<Control | null>(null);
  const [cursor, setCursor] = useState("default");
  const [quality, setQuality] = useState(60);
  const [fit, setFit] = useState(true);
  const [firstMs, setFirstMs] = useState<number | null>(null);
  const [attempt, setAttempt] = useState(0);
  const [notice, setNotice] = useState("");
  const [pulled, setPulled] = useState<string | null>(null);
  const [transfers, setTransfers] = useState<Transfer[]>([]);
  const [switching, setSwitching] = useState(false);
  const monitorRef = useRef(0);
  monitorRef.current = monitor;
  const qualityRef = useRef(60);
  qualityRef.current = quality;
  const pulling = useRef(false);
  const nextId = useRef(0);
  const stopped = useRef(new Set<number>());

  const send = useCallback((data: Uint8Array<ArrayBuffer>) => {
    const ws = socket.current;
    if (ws && ws.readyState === WebSocket.OPEN) ws.send(data);
  }, []);

  const update = useCallback((id: number, patch: Partial<Transfer>) => setTransfers((all) => all.map((t) => (t.id === id ? { ...t, ...patch } : t))), []);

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
      ws.send(encodeViewer({ quality: qualityRef.current, monitor: monitorRef.current }));
    };
    ws.onmessage = (ev: MessageEvent<ArrayBuffer>) => {
      const m = decode(ev.data);
      if (!m) return;
      switch (m.type) {
        case "hello":
          setHello(m.hello);
          break;
        case "control":
          setControl(m.control);
          break;
        case "cursor":
          setCursor(m.shape);
          break;
        case "clip":
          if (!pulling.current) break;
          pulling.current = false;
          setPulled(m.text);
          navigator.clipboard
            ?.writeText(m.text)
            .then(() => setNotice(`Copied ${m.text.length} characters from the computer to your clipboard.`))
            .catch(() => setNotice("Your browser did not let this page write to your clipboard. Copy the text below."));
          break;
        case "fileack":
          stopped.current.add(m.status.id);
          setTransfers((all) => all.map((t) => (t.id === m.status.id ? { ...t, state: m.status.state, detail: m.status.detail } : t)));
          break;
        case "frame": {
          if (m.frame.monitor !== monitorRef.current) break;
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

  const paused = control?.paused === true;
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

  const pull = () => {
    pulling.current = true;
    setPulled(null);
    setNotice("Asking the computer for its clipboard…");
    send(encodeViewer({ clipGet: true }));
  };
  const push = async () => {
    try {
      const txt = await navigator.clipboard.readText();
      if (utf8Length(txt) > MAX_CLIP) {
        setNotice("The text is larger than 256 KB, which is more than a session carries.");
        return;
      }
      send(encodeClipSet(txt));
      setNotice(`Sent ${txt.length} characters to the computer's clipboard.`);
    } catch {
      setNotice("Your browser did not let this page read your clipboard.");
    }
  };

  const sendFile = async (file: File) => {
    const id = ++nextId.current;
    const problem = file.size > MAX_FILE ? "The file is larger than 100 MB." : fileNameProblem(file.name);
    setTransfers((all) => [...all, { id, name: file.name, size: file.size, sent: 0, state: problem ? "failed" : "sending", detail: problem ?? undefined }]);
    if (problem) return;
    const ws = socket.current;
    if (!ws) return;
    send(encodeFileBegin(id, file.name, file.size));
    for (let off = 0; off < file.size; off += MAX_CHUNK) {
      // The socket's own queue is kept short, so a large file does not fill the browser's memory.
      while (ws.bufferedAmount > 1 << 20) await sleep(20);
      if (stopped.current.has(id) || ws.readyState !== WebSocket.OPEN) {
        send(encodeFileAbort(id));
        return;
      }
      const end = Math.min(file.size, off + MAX_CHUNK);
      send(encodeFileChunk(id, new Uint8Array(await file.slice(off, end).arrayBuffer())));
      update(id, { sent: end });
    }
    send(encodeFileEnd(id));
    setTransfers((all) => all.map((t) => (t.id === id && t.state === "sending" ? { ...t, sent: file.size, state: "waiting" } : t)));
  };

  const live = status === "live" || status === "waiting";
  const clipOk = hello?.clipboard === true && control?.clipboard !== false && !paused;
  const filesOk = hello?.files === true && control?.files !== false && !paused;
  const canSwitch = hello?.engines?.includes("meshagent") === true && status !== "closed" && !switching;
  const scaleText = (x: { scale?: number }) => (x.scale && x.scale !== 100 ? `, ${x.scale}% scaling` : "");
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
          <div className="ml-auto flex flex-wrap items-end gap-2">
            {hello && hello.monitors.length > 1 && (
              <SelectField
                label="Screen"
                value={String(monitor)}
                onChange={(e) => {
                  const next = Number(e.target.value);
                  setMonitor(next);
                  send(encodeViewer({ monitor: next, refresh: true }));
                }}
              >
                {hello.monitors.map((x, i) => (
                  <option key={x.id} value={i}>
                    {x.primary ? "Main screen" : `Screen ${i + 1}`} ({x.w}x{x.h}
                    {scaleText(x)})
                  </option>
                ))}
              </SelectField>
            )}
            <SelectField label="Size" value={fit ? "fit" : "full"} onChange={(e) => setFit(e.target.value === "fit")}>
              <option value="fit">Fit to the window</option>
              <option value="full">Full size (1:1)</option>
            </SelectField>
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
        <div className="flex flex-wrap items-center gap-2">
          <Button variant="secondary" disabled={!clipOk || !live} onClick={pull} title="Copy the text on the user's clipboard to yours">
            Copy from the computer
          </Button>
          <Button variant="secondary" disabled={!clipOk || !live} onClick={() => void push()} title="Put the text on your clipboard on the user's clipboard">
            Paste to the computer
          </Button>
          <Button variant="secondary" disabled={!filesOk || !live} onClick={() => fileInput.current?.click()} title="Send files to the user's Downloads folder">
            Send a file
          </Button>
          <input
            ref={fileInput}
            type="file"
            multiple
            hidden
            aria-label="Choose files to send"
            onChange={(e) => {
              const files = Array.from(e.target.files ?? []);
              e.target.value = "";
              void (async () => {
                for (const f of files) await sendFile(f);
              })();
            }}
          />
          {canSwitch && (
            <Button
              variant="secondary"
              title="End the Direct engine and continue this session with MeshAgent"
              onClick={() => {
                setSwitching(true);
                send(encodeViewer({ switch: "meshagent" }));
              }}
            >
              Try MeshAgent
            </Button>
          )}
          {hello && !clipOk && !paused && <span className="text-xs text-muted">{hello.clipboard ? "The user has switched the clipboard off." : "Clipboard is not available on this computer."}</span>}
          {hello && !filesOk && !paused && <span className="text-xs text-muted">{hello.files ? "The user has switched files off." : "Files are not available on this computer."}</span>}
          {switching && <span className="text-xs text-muted">Switching to MeshAgent…</span>}
        </div>
        {notice && (
          <p className="text-xs text-muted" role="status">
            {notice}
          </p>
        )}
        {pulled !== null && <textarea readOnly aria-label="Text from the computer's clipboard" className="h-16 w-full rounded-md border border-border bg-surface p-2 text-xs" value={pulled} />}
        {transfers.length > 0 && (
          <ul className="space-y-1 text-xs" aria-label="Files sent">
            {transfers.map((t) => (
              <li key={t.id}>
                <span className="font-medium">{t.name}</span>: {transferText(t)}
              </li>
            ))}
          </ul>
        )}
        {paused && (
          <p role="alert" className="rounded-md border border-border bg-surface px-3 py-2">
            The user paused the session. Nothing is shared and no input is taken until they resume it.
          </p>
        )}
        {control?.secure && (
          <p role="alert" className="rounded-md border border-border bg-surface px-3 py-2">
            Windows is showing a security prompt or the lock screen. You cannot see or control it. Ask the user to click it.
          </p>
        )}
        <div className={fit ? "" : "max-h-[75vh] overflow-auto rounded-md border border-border"}>
          <canvas
            ref={canvas}
            tabIndex={0}
            aria-label="The computer's screen. Click it to control the computer with your mouse and keyboard."
            className={
              fit
                ? "max-h-[75vh] w-full rounded-md border border-border bg-black object-contain outline-none focus:ring-2 focus:ring-accent"
                : "bg-black outline-none focus:ring-2 focus:ring-accent"
            }
            style={{
              aspectRatio: m ? `${m.w} / ${m.h}` : "16 / 9",
              cursor: !live || paused ? "not-allowed" : cursor,
              // Full size: one picture pixel to one screen pixel, whatever the browser's own scaling.
              ...(fit || !m ? {} : { width: `${m.w / (window.devicePixelRatio || 1)}px` }),
            }}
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
        </div>
        <p className="text-xs text-muted">Windows security prompts and the lock screen cannot be seen or controlled in a Quick Assist session; the user clicks those. The user can pause the session or switch the clipboard and files off at any time from the bar on their screen.</p>
      </div>
    </Dialog>
  );
}
