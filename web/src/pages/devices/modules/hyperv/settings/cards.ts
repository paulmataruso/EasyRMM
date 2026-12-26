import type { ComponentType } from "react";
import type { Device, Permission } from "../../../../../api/types";
import { GUARDIAN_SETTINGS_CARDS } from "../guardian/cards";
import { NETWORK_SETTINGS_CARDS } from "../network/cards";
import { STORAGE_SETTINGS_CARDS } from "../storage/cards";
import type { VmDetail } from "../types";

// The cards of a VM's Settings view that packages other than WP-SET fill (brief 2): WP-ST adds Disks and DVD in `storage/cards.ts`, WP-N adds
// Network in `network/cards.ts`, W3-6a adds Security in `guardian/cards.ts`. Each is a card, not a view: the Settings view lays them out after its own, by `order`.

export interface SettingsCard {
  id: string;
  label: string;
  /** Whether the person may see the card; changing what it shows still needs the action's own permission. */
  permission: Permission;
  /** Placement among the cards of other packages: the lowest first. */
  order: number;
  component: ComponentType<{ device: Device; vm: VmDetail }>;
}

export const SETTINGS_CARDS: readonly SettingsCard[] = [...STORAGE_SETTINGS_CARDS, ...NETWORK_SETTINGS_CARDS, ...GUARDIAN_SETTINGS_CARDS];
