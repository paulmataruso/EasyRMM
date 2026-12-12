import type { Device } from "../../../../../api/types";
import { useWinmodRead } from "../../winmod";

// The switches of a host (ADR-0099 section 10, `hyperv.switch_list`), read by the New VM and Import wizards for their switch menus. WP-N owns
// this file after P0 and may change the shapes to what its Go types are; the wizards read only `switches[].id`, `name` and `type`.

export interface HvSwitch {
  id: string;
  name: string;
  /** "external", "internal" or "private". */
  type: string;
  /** The description of the physical adapter an external switch is bound to; empty for the others. */
  boundAdapter: string;
  allowManagementOS: boolean;
  vmCount: number;
  notes: string;
  /** Switch Embedded Teaming. */
  embeddedTeaming: boolean;
}

export interface HvAdapter {
  id: string;
  name: string;
  description: string;
  linkState: string;
}

export interface HvSwitchList {
  switches: HvSwitch[];
  adapters: HvAdapter[];
  /** The host is a failover cluster node. */
  clusterNode: boolean;
}

/** The host's switches, kept fresh while the tab is open. */
export function useSwitches(device: Device, enabled = true) {
  return useWinmodRead<HvSwitchList>(device.id, "hyperv.switch_list", {}, enabled);
}
