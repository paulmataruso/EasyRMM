import type { SettingsCard } from "../settings/cards";
import { VmNetworkCard } from "./VmNetworkCard";

/** The Network card of a VM's Settings view (WP-N). */
export const NETWORK_SETTINGS_CARDS: readonly SettingsCard[] = [{ id: "network", label: "Network", permission: "hyperv.view", order: 30, component: VmNetworkCard }];
