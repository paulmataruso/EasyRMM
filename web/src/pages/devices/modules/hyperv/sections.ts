import type { ComponentType } from "react";
import type { Device, Permission } from "../../../../api/types";
import { HYPERV_AREAS } from "./areas";
import { Credentials } from "./credentials/Credentials";
import { Machines } from "./core/Machines";
import { Overview } from "./core/Overview";
import { Tasks } from "./tasks/Tasks";
import type { HvStatus } from "./types";

// The sections of the Hyper-V tab (ADR-0099 section 9), chosen with a Segmented control as the Roles tab does. A work package adds its
// sections in its own folder's index.ts (area.ts); Switches, Disks and Events come that way.

export interface HyperVSection {
  id: string;
  label: string;
  permission: Permission;
  component: ComponentType<{ device: Device }>;
  /** A section that only some hosts have: whether this one does, from its status (null while unread). */
  when?: (status: HvStatus | null) => boolean;
}

export const HYPERV_SECTIONS: readonly HyperVSection[] = [
  { id: "overview", label: "Overview", permission: "hyperv.view", component: Overview },
  { id: "machines", label: "Virtual machines", permission: "hyperv.view", component: Machines },
  { id: "tasks", label: "Tasks", permission: "hyperv.view", component: Tasks },
  { id: "credentials", label: "Credentials", permission: "device.remote_desktop", component: Credentials },
  // The work packages' sections (areas.ts): Switches, Disks, Events and the like.
  ...HYPERV_AREAS.flatMap((a) => a.sections),
];
