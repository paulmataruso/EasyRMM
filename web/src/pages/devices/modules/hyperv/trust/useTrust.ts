import { useMutation, useQueryClient } from "@tanstack/react-query";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
import { refusalText } from "../refusals";
import type { TrustStatus } from "./types";

export const TRUST_STATUS = "hyperv.host_trust_status";

export function useTrustStatus(deviceId: string, enabled = true) {
  return useWinmodRead<TrustStatus>(deviceId, TRUST_STATUS, {}, enabled, 60);
}

/**
 * Runs one of the card's changes on this computer. The computer's name is the typed subject of all of them; a grant also asks for a step-up,
 * which the API client handles. A refusal comes back as the sentence of the refusal table.
 */
export function useTrustChange(deviceId: string, deviceName: string, action: string) {
  const client = useQueryClient();
  return useMutation<unknown, Error, Record<string, unknown>>({
    mutationFn: async (params) => {
      const out = await runWinmod<unknown>(deviceId, action, { device: deviceName, ...params }, confirmText(action, deviceName));
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", deviceId], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}
