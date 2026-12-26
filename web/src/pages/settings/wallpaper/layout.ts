// The rules the editor shares with the renderer (internal/wallpaperdesign): the fields, how a text's lines are filled,
// and how a layer is placed from its anchor.

import type { Anchor, Design, Layer } from "../../../api/wallpaperTypes";

export const BUILTIN = "builtin";

export const FIELDS: { name: string; label: string; sample: string }[] = [
  { name: "device.name", label: "Computer name", sample: "ACCT-LT-014" },
  { name: "device.ip", label: "IP addresses", sample: "192.168.10.42" },
  { name: "device.os", label: "Operating system", sample: "Microsoft Windows 11 Pro 24H2" },
  { name: "device.uptime", label: "Uptime", sample: "3 d 4 h" },
  { name: "device.user", label: "Signed-in user", sample: "NORTHWIND\\j.rivera" },
  { name: "device.domain", label: "Domain", sample: "northwind.local" },
  { name: "device.serial", label: "Serial number", sample: "5CG1234XYZ" },
  { name: "device.model", label: "Model", sample: "EliteBook 840 G9" },
  { name: "org.name", label: "Organization", sample: "Northwind Traders" },
  { name: "site.name", label: "Site", sample: "Head office" },
  { name: "technician.name", label: "Technician", sample: "Sam Technician" },
  { name: "date", label: "Date", sample: "2026-12-26" },
];

const SAMPLE = new Map(FIELDS.map((f) => [f.name, f.sample]));

export interface Line {
  label: string;
  value: string;
  column: boolean;
}

/** A text's lines with the fields filled with sample data; a tab starts the second column. */
export function sampleLines(text: string): Line[] {
  const fill = (s: string) => s.replace(/\{([a-z]+(?:\.[a-z]+)?)\}/g, (m, name: string) => SAMPLE.get(name) ?? m);
  return text.split("\n").map((raw) => {
    const tab = raw.indexOf("\t");
    if (tab < 0) return { label: "", value: fill(raw), column: false };
    return { label: fill(raw.slice(0, tab)), value: fill(raw.slice(tab + 1).replaceAll("\t", " ")), column: true };
  });
}

export const ANCHORS: { id: Anchor; label: string }[] = [
  { id: "top-left", label: "Top left" },
  { id: "top", label: "Top" },
  { id: "top-right", label: "Top right" },
  { id: "left", label: "Left" },
  { id: "center", label: "Center" },
  { id: "right", label: "Right" },
  { id: "bottom-left", label: "Bottom left" },
  { id: "bottom", label: "Bottom" },
  { id: "bottom-right", label: "Bottom right" },
];

type Across = "left" | "center" | "right";
type Down = "top" | "center" | "bottom";

export function sides(anchor: Anchor): [Across, Down] {
  return [
    anchor.endsWith("left") ? "left" : anchor.endsWith("right") ? "right" : "center",
    anchor.startsWith("top") ? "top" : anchor.startsWith("bottom") ? "bottom" : "center",
  ];
}

function anchorOf(across: Across, down: Down): Anchor {
  if (down === "center") return across;
  if (across === "center") return down;
  return `${down}-${across}`;
}

/** Where a layer's box goes on the stage, in CSS. */
export function placement(layer: Layer): { left?: string; right?: string; top?: string; bottom?: string; transform?: string } {
  const [across, down] = sides(layer.anchor);
  const shift = `translate(${across === "center" ? "-50%" : "0"}, ${down === "center" ? "-50%" : "0"})`;
  return {
    ...(across === "right" ? { right: `${layer.x}%` } : { left: across === "left" ? `${layer.x}%` : `${50 + layer.x}%` }),
    ...(down === "bottom" ? { bottom: `${layer.y}%` } : { top: down === "top" ? `${layer.y}%` : `${50 + layer.y}%` }),
    ...(shift !== "translate(0, 0)" && { transform: shift }),
  };
}

/** A layer's box on the stage, in percent of the stage. */
export interface Box {
  left: number;
  top: number;
  width: number;
  height: number;
}

/** The box of a layer whose size on the stage is width by height percent. */
export function boxOf(layer: Layer, width: number, height: number): Box {
  const [across, down] = sides(layer.anchor);
  const left = across === "left" ? layer.x : across === "right" ? 100 - layer.x - width : 50 + layer.x - width / 2;
  const top = down === "top" ? layer.y : down === "bottom" ? 100 - layer.y - height : 50 + layer.y - height / 2;
  return { left, top, width, height };
}

/** The safe margin a dragged layer snaps to, in percent of the width and height. */
export const SAFE = { x: 2, y: 3 };

const round = (v: number) => Math.round(v * 10) / 10;

function snap(v: number, targets: number[]): number {
  return targets.find((t) => Math.abs(v - t) <= 1.2) ?? v;
}

/**
 * The anchor and offsets for a box dropped somewhere: the anchor of the third of the screen its middle is in, snapped to
 * the edge, the safe margin or the middle.
 */
export function anchorAt(box: Box): { anchor: Anchor; x: number; y: number } {
  const left = Math.max(0, Math.min(box.left, 100 - box.width));
  const top = Math.max(0, Math.min(box.top, 100 - box.height));
  const cx = left + box.width / 2;
  const cy = top + box.height / 2;
  const across: Across = cx < 100 / 3 ? "left" : cx > 200 / 3 ? "right" : "center";
  const down: Down = cy < 100 / 3 ? "top" : cy > 200 / 3 ? "bottom" : "center";
  const x = across === "left" ? snap(left, [SAFE.x, 0]) : across === "right" ? snap(100 - left - box.width, [SAFE.x, 0]) : snap(cx - 50, [0]);
  const y = down === "top" ? snap(top, [SAFE.y, 0]) : down === "bottom" ? snap(100 - top - box.height, [SAFE.y, 0]) : snap(cy - 50, [0]);
  return { anchor: anchorOf(across, down), x: round(x), y: round(y) };
}

/** An id no layer of the design has. */
export function newId(design: Design): string {
  const used = new Set(design.layers.map((l) => l.id));
  let n = design.layers.length + 1;
  while (used.has(`layer-${n}`)) n++;
  return `layer-${n}`;
}

export function layerName(layer: Layer): string {
  if (layer.type === "image") return "Picture";
  return sampleLines(layer.text)
    .map((l) => `${l.label} ${l.value}`.trim())
    .find((l) => l !== "") ?? "Text";
}
