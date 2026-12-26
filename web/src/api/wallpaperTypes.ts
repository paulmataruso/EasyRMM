// The session wallpaper designs (ADR-0142): the document the editor writes and the agent draws
// (internal/wallpaperdesign), and the settings page.

export type Anchor = "top-left" | "top" | "top-right" | "left" | "center" | "right" | "bottom-left" | "bottom" | "bottom-right";
export type Fit = "fill" | "fit" | "stretch" | "center" | "tile";
export type FontName = "sans" | "sans-bold" | "mono";

export interface Overlay {
  color: string;
  opacity: number;
}

interface Placed {
  id: string;
  anchor: Anchor;
  /** Percent of the screen's width and height: inward from the anchored edge, or from the middle. */
  x: number;
  y: number;
}

export interface ImageLayer extends Placed {
  type: "image";
  image: string;
  width: number;
  opacity: number;
}

export interface TextLayer extends Placed {
  type: "text";
  text: string;
  font: FontName;
  size: number;
  maxWidth: number;
  color: string;
  labelColor?: string;
  align: "left" | "center" | "right";
  lineSpacing: number;
  shadow?: boolean;
  outline?: boolean;
  panel?: Overlay;
}

export type Layer = ImageLayer | TextLayer;

export interface Design {
  schemaVersion: 1;
  background: { color: string; image?: string; fit?: Fit; overlay?: Overlay };
  /** The first is at the bottom. */
  layers: Layer[];
}

export interface DesignSummary {
  id: string;
  name: string;
}

export interface DesignView extends DesignSummary {
  document: Design;
}

export interface WallpaperOrganization {
  id: string;
  name: string;
  show: boolean;
  /** "default", "builtin" or a design's id. */
  design: string;
}

export interface WallpaperOverview {
  designs: DesignSummary[];
  default: string;
  organizations: WallpaperOrganization[];
}

/** What one organization's computers show: all that its own administrator is told. */
export interface WallpaperShown {
  design: string;
  show: boolean;
}

export interface WallpaperPreview {
  png: string;
  missing: string[];
}
