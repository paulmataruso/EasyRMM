import { useMutation, useQueryClient } from "@tanstack/react-query";
import { runWinmod } from "../../winmod";
import type { Change } from "../../roles/kit";
import { refusalText } from "../refusals";

/**
 * A Hyper-V change for the shared dialogs (`ActionDialog`, `FormDialog`): the same shape as `useWinmodChange`, but a refusal comes back as
 * the sentence of the Hyper-V refusal table (what happened and what to do next), not the script's own message. A success drops the host's
 * reads, so the switch list and the VM's detail show the change at once.
 */
export function useNetworkChange(deviceId: string): Change {
  const client = useQueryClient();
  return useMutation<unknown, Error, { action: string; params: Record<string, unknown>; confirm?: string }>({
    mutationFn: async ({ action, params, confirm }) => {
      const out = await runWinmod<unknown>(deviceId, action, params, confirm);
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSuccess: () => client.invalidateQueries({ queryKey: ["winmod", deviceId], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}
