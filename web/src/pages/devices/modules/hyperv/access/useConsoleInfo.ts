import type { Device } from "../../../../../api/types";
import { useWinmodRead } from "../../winmod";
import type { ConsoleInfoResult } from "./contract.gen";

/** The host's own facts about its console and its guest addresses (`console_info`); one read serves both dialogs. */
export function useConsoleInfo(device: Device, vmId: string) {
  return useWinmodRead<ConsoleInfoResult>(device.id, "hyperv.console_info", { vmId }, true, 30);
}
