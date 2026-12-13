import { useMutation, useQueryClient } from "@tanstack/react-query";
import { confirmText, runWinmod } from "../../winmod";
import { refusalText } from "../refusals";

/** Runs one host action (tier 2: the computer's name is the subject). A refusal comes back as the sentence of the refusal table. */
export function useHostChange(deviceId: string, deviceName: string) {
  const client = useQueryClient();
  return useMutation<unknown, Error, { action: string; params?: Record<string, unknown> }>({
    mutationFn: async ({ action, params }) => {
      const out = await runWinmod<unknown>(deviceId, action, { device: deviceName, ...params }, confirmText(action, deviceName));
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", deviceId], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}
