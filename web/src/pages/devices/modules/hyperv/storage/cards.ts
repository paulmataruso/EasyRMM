import type { SettingsCard } from "../settings/cards";
import { VmDisksCard, VmDvdCard } from "./VmDisksCard";

/** The Disks and DVD cards of a VM's Settings view (WP-ST). */
export const STORAGE_SETTINGS_CARDS: readonly SettingsCard[] = [
  { id: "disks", label: "Hard drives", permission: "hyperv.view", order: 20, component: VmDisksCard },
  { id: "dvd", label: "DVD drives", permission: "hyperv.view", order: 21, component: VmDvdCard },
];
