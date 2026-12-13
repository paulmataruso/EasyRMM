import type { Device } from "../../../../../api/types";
import { useWinmodRead } from "../../winmod";
import type { HvStatus } from "../types";

/** Whether the computer does not check in. It is the status read's own flag, which the tab already keeps fresh. */
export function useOffline(device: Device): boolean {
  return useWinmodRead<HvStatus>(device.id, "hyperv.status", {}).data?.offline === true;
}
