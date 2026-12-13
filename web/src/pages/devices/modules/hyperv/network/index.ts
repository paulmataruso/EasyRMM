import type { HyperVArea } from "../area";
import { NIC_VM_ACTIONS } from "./nicActions";
import { SwitchesSection } from "./SwitchesSection";

/** WP-N: what the Virtual switches and adapters package adds to the tab: the Switches section and "Add network adapter" in a VM's menu. Its Settings card is in `cards.ts`. */
export const NETWORK_AREA: HyperVArea = {
  vmActions: NIC_VM_ACTIONS,
  toolbar: [],
  views: [],
  sections: [{ id: "switches", label: "Switches", permission: "hyperv.view", component: SwitchesSection }],
};
