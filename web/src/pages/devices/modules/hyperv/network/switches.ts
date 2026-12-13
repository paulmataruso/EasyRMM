import type { Device } from "../../../../../api/types";
import { useWinmodRead } from "../../winmod";

// The switches of a host (ADR-0099 section 10, `hyperv.switch_list`), as the Go types of `winmod/hyperv/network` keep them. The New VM and
// Import wizards read `switches[].id`, `name` and `type` for their switch menus; WP-N's Switches section and the adapter dialogs read the rest.

export interface HvSwitch {
  id: string;
  name: string;
  /** "external", "internal" or "private". */
  type: string;
  /** The description of the physical adapter an external switch is bound to; empty for the others. */
  boundAdapter: string;
  allowManagementOS: boolean;
  /** How many virtual machines have an adapter on the switch. */
  vmCount: number;
  notes: string;
  /** Switch Embedded Teaming. */
  embeddedTeaming: boolean;
}

/** A physical network adapter of the host. */
export interface HvAdapter {
  id: string;
  name: string;
  description: string;
  /** An enum name in snake case: "up", "disconnected". */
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

/** The most characters a switch's notes take (the same bound as the server's). */
export const SWITCH_NOTES_MAX = 256;

/** A name Hyper-V and the console both accept for a switch or an adapter: not blank, no pattern or path characters. The server checks again. */
export function nameProblem(name: string): string | null {
  if (name.trim() === "") return "Give it a name.";
  if (name !== name.trim()) return "The name must not start or end with a space.";
  if (name.length > 100) return "The name is at most 100 characters.";
  if (/[*?[\]`\\/:"<>|]/.test(name)) return "The name must not contain * ? [ ] ` \\ / : \" < > |.";
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001f\u007f]/.test(name)) return "The name must not contain control characters.";
  return null;
}

/** What each kind of switch is for, in one line. */
export const SWITCH_KIND_TEXT: Record<string, string> = {
  private: "Private: only the virtual machines on it can talk to each other.",
  internal: "Internal: the virtual machines on it and this computer can talk to each other. It does not reach the network.",
  external: "External: bound to a physical network adapter, so the virtual machines reach the network.",
};
