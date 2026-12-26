// The editor's picture of the screen. Sizes are container units, so the stage looks the same at any width; the fonts are
// the ones the agent draws with.

import { useRef, useState, type CSSProperties, type KeyboardEvent, type PointerEvent } from "react";
import type { Design, ImageLayer, Layer, TextLayer } from "../../../api/wallpaperTypes";
import { cx } from "../../../components/ui";
import { anchorAt, boxOf, layerName, placement, sampleLines, sides, type Box } from "./layout";

const FONT_FAMILY = { sans: "'EasyRMM Go Sans', sans-serif", "sans-bold": "'EasyRMM Go Bold', sans-serif", mono: "'EasyRMM Go Mono', monospace" };

export function rgba(color: string, opacity: number): string {
  const n = Number.parseInt(color.slice(1), 16);
  return `rgba(${(n >> 16) & 255}, ${(n >> 8) & 255}, ${n & 255}, ${opacity})`;
}

interface Drag {
  id: string;
  mode: "move" | "size";
  x: number;
  y: number;
  box: Box;
  width: number;
  run: string;
}

export interface StageProps {
  design: Design;
  /** The screen's shape, width over height. */
  aspect: number;
  assetUrl: (sha: string) => string;
  selected: string | null;
  readOnly: boolean;
  onSelect: (id: string | null) => void;
  /** Changes of one run (a drag, a held arrow key) are one undo step. */
  onChange: (id: string, patch: Partial<ImageLayer> | Partial<TextLayer>, run: string) => void;
  onSettle: () => void;
  onRemove: (id: string) => void;
}

export function Stage({ design, aspect, assetUrl, selected, readOnly, onSelect, onChange, onSettle, onRemove }: StageProps) {
  const stage = useRef<HTMLDivElement>(null);
  const drag = useRef<Drag | null>(null);
  const runs = useRef(0);
  // The background picture's own width, for the fits that keep its pixels (drawn on a screen 1080 pixels high).
  const [natural, setNatural] = useState<{ sha: string; width: number } | null>(null);
  const { background } = design;
  const screenWidth = 1080 * aspect;
  const naturalWidth = natural && natural.sha === background.image ? (natural.width / screenWidth) * 100 : 0;

  function start(e: PointerEvent<HTMLElement>, layer: Layer, mode: Drag["mode"]) {
    e.stopPropagation();
    onSelect(layer.id);
    if (readOnly || e.button !== 0) return;
    const element = e.currentTarget.closest<HTMLElement>("[data-layer]");
    const outer = stage.current?.getBoundingClientRect();
    if (!element || !outer || outer.width === 0) return;
    const r = element.getBoundingClientRect();
    const width = (r.width / outer.width) * 100;
    const height = (r.height / outer.height) * 100;
    runs.current += 1;
    drag.current = { id: layer.id, mode, x: e.clientX, y: e.clientY, box: boxOf(layer, width, height), width: layer.type === "image" ? layer.width : 0, run: `drag-${runs.current}` };
    e.currentTarget.setPointerCapture?.(e.pointerId);
    e.preventDefault();
    element.focus();
  }

  function move(e: PointerEvent<HTMLDivElement>) {
    const d = drag.current;
    const outer = stage.current?.getBoundingClientRect();
    const layer = d && design.layers.find((l) => l.id === d.id);
    if (!d || !outer || !layer) return;
    const dx = ((e.clientX - d.x) / outer.width) * 100;
    const dy = ((e.clientY - d.y) / outer.height) * 100;
    if (d.mode === "move") {
      onChange(d.id, anchorAt({ ...d.box, left: d.box.left + dx, top: d.box.top + dy }), d.run);
      return;
    }
    // The handle is on the corner away from the anchor; a centered picture grows on both sides.
    const [across] = sides(layer.anchor);
    const grow = across === "right" ? -dx : across === "center" ? 2 * dx : dx;
    onChange(d.id, { width: Math.round(Math.max(1, Math.min(100, d.width + grow)) * 10) / 10 }, d.run);
  }

  function end() {
    if (drag.current) onSettle();
    drag.current = null;
  }

  function key(e: KeyboardEvent, layer: Layer) {
    if (readOnly) return;
    if (e.key === "Delete" || e.key === "Backspace") {
      e.preventDefault();
      onRemove(layer.id);
      return;
    }
    const step = e.shiftKey ? 5 : 0.5;
    const by: Record<string, [number, number]> = { ArrowLeft: [-step, 0], ArrowRight: [step, 0], ArrowUp: [0, -step], ArrowDown: [0, step] };
    const d = by[e.key];
    if (!d) return;
    e.preventDefault();
    // Offsets grow inward, so against a right or bottom anchor the arrow counts the other way.
    const [across, down] = sides(layer.anchor);
    const clamp = (v: number) => Math.round(Math.max(-100, Math.min(100, v)) * 10) / 10;
    onChange(layer.id, { x: clamp(layer.x + (across === "right" ? -d[0] : d[0])), y: clamp(layer.y + (down === "bottom" ? -d[1] : d[1])) }, `nudge-${layer.id}`);
  }

  return (
    <div
      ref={stage}
      data-testid="wallpaper-stage"
      role="group"
      aria-label="Wallpaper preview"
      className="relative w-full touch-none overflow-hidden rounded-md border border-line select-none"
      style={{ aspectRatio: String(aspect), backgroundColor: background.color, containerType: "size" }}
      onPointerDown={() => onSelect(null)}
      onPointerMove={move}
      onPointerUp={end}
      onPointerCancel={end}
    >
      {background.image && (
        <>
          <img
            src={assetUrl(background.image)}
            alt=""
            draggable={false}
            onLoad={(e) => setNatural({ sha: background.image ?? "", width: e.currentTarget.naturalWidth })}
            className={cx(
              "pointer-events-none absolute max-w-none",
              background.fit === "center" ? "top-1/2 left-1/2 -translate-x-1/2 -translate-y-1/2" : "inset-0 size-full",
              background.fit === "tile" && "invisible",
            )}
            style={{ objectFit: background.fit === "fit" ? "contain" : background.fit === "stretch" ? "fill" : "cover", ...(background.fit === "center" && { width: `${naturalWidth}cqw` }) }}
          />
          {background.fit === "tile" && (
            <div className="pointer-events-none absolute inset-0" style={{ backgroundImage: `url("${assetUrl(background.image)}")`, backgroundSize: `${naturalWidth}cqw` }} />
          )}
        </>
      )}
      {background.overlay && <div className="pointer-events-none absolute inset-0" style={{ backgroundColor: rgba(background.overlay.color, background.overlay.opacity) }} />}
      {design.layers.map((layer) => (
        <div
          key={layer.id}
          data-layer={layer.id}
          tabIndex={0}
          role="button"
          aria-pressed={selected === layer.id}
          aria-label={`Layer: ${layerName(layer)}`}
          className={cx("absolute w-max", !readOnly && "cursor-move", selected === layer.id && "outline-2 outline-offset-1 outline-accent")}
          style={placement(layer)}
          onPointerDown={(e) => start(e, layer, "move")}
          onFocus={() => onSelect(layer.id)}
          onKeyDown={(e) => key(e, layer)}
          onKeyUp={onSettle}
        >
          {layer.type === "image" ? (
            <img src={assetUrl(layer.image)} alt="" draggable={false} className="pointer-events-none block h-auto max-w-none" style={{ width: `${layer.width}cqw`, opacity: layer.opacity }} />
          ) : (
            <TextBox layer={layer} />
          )}
          {layer.type === "image" && selected === layer.id && !readOnly && (
            <span
              data-testid="resize-handle"
              aria-hidden
              className={cx(
                "absolute size-3 rounded-sm border border-accent-fg bg-accent",
                sides(layer.anchor)[0] === "right" ? "-left-1.5" : "-right-1.5",
                sides(layer.anchor)[1] === "bottom" ? "-top-1.5" : "-bottom-1.5",
              )}
              onPointerDown={(e) => start(e, layer, "size")}
            />
          )}
        </div>
      ))}
    </div>
  );
}

function TextBox({ layer }: { layer: TextLayer }) {
  const lines = sampleLines(layer.text);
  const columns = lines.some((l) => l.column);
  const style: CSSProperties = {
    fontFamily: FONT_FAMILY[layer.font],
    fontSize: `${layer.size}cqh`,
    lineHeight: layer.lineSpacing,
    maxWidth: `${layer.maxWidth}cqw`,
    color: layer.color,
    textAlign: layer.align,
    ...(layer.panel && { backgroundColor: rgba(layer.panel.color, layer.panel.opacity), padding: "0.6em" }),
    ...(layer.shadow && { textShadow: "0.08em 0.08em 0 rgba(0, 0, 0, 0.7)" }),
    ...(layer.outline && { WebkitTextStroke: "0.11em black", paintOrder: "stroke fill" }),
  };
  return (
    <div className={cx("whitespace-pre-wrap break-words", columns && "grid grid-cols-[minmax(0,max-content)_minmax(0,1fr)]")} style={style}>
      {lines.map((l, i) =>
        l.column ? (
          <div key={i} className="contents text-left">
            <span style={{ color: layer.labelColor, paddingRight: "1.2em" }}>{l.label}</span>
            <span>{l.value}</span>
          </div>
        ) : (
          <div key={i} className={cx("min-h-[1lh]", columns && "col-span-2")}>
            {l.value}
          </div>
        ),
      )}
    </div>
  );
}
