import type { SettingsCard } from "../settings/cards";
import { SecurityCard } from "./SecurityCard";

/** The Security card of a VM's Settings view (W3-6a): which hosts can open the VM's TPM, and Let another host open it. */
export const GUARDIAN_SETTINGS_CARDS: readonly SettingsCard[] = [{ id: "security", label: "Security", permission: "hyperv.view", order: 40, component: SecurityCard }];
