import type { HyperVArea } from "../area";
import { DisksSection } from "./DisksSection";

/** WP-ST: what the Virtual disks package adds to the tab (the Disks section). Its Settings cards are in `cards.ts`. */
export const STORAGE_AREA: HyperVArea = {
  vmActions: [],
  toolbar: [],
  views: [],
  sections: [{ id: "disks", label: "Disks", permission: "hyperv.view", component: DisksSection }],
};
