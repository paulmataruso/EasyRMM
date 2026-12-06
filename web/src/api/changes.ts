// A computer's revertible changes (package CH): one open change per computer, kept by a person or put back by the host.

import { useApi, useApiMutation } from "./hooks";
import { api } from "./client";

export type ChangeStatus =
  | "previewed"
  | "armed"
  | "kept"
  | "reverting"
  | "reverted"
  | "revert_failed"
  | "refused"
  | "undone"
  | "unknown";

export interface DeviceChange {
  id: string;
  deviceId: string;
  /** firewall_policy, firewall_rule, linux_ssh, hyperv_switch. */
  module: string;
  /** manual: a person keeps it. roundtrip: the server keeps it once the computer has answered. */
  kind: "manual" | "roundtrip";
  status: ChangeStatus;
  open: boolean;
  windowSeconds: number;
  armedAt: string | null;
  /** When the host puts the change back unless it is kept. */
  deadline: string | null;
  keepJobId: string | null;
  alreadyReverted: boolean;
  createdAt: string;
  keptAt: string | null;
  closedAt: string | null;
  hostState: Record<string, unknown> | null;
}

interface ChangeAnswer {
  change: DeviceChange;
  job: { id: string } | null;
}

const OPEN_POLL_MS = 3000;

/**
 * The computer's open change and its last closed ones, and what to do with the open one. The list is read every few
 * seconds while a change is open, so the banner follows the host's record.
 */
export function useDeviceChange(deviceId: string | null) {
  const path = deviceId ? `/devices/${deviceId}/changes` : null;
  const query = useApi<{ changes: DeviceChange[] }>(path, undefined, {
    refetchInterval: (data) => (data?.changes.some((c) => c.open) ? OPEN_POLL_MS : false),
  });
  const refresh = path ? [path] : [];
  const keep = useApiMutation((id: string) => api.post<ChangeAnswer>(`${path}/${id}/keep`), { invalidate: refresh });
  const revert = useApiMutation((id: string) => api.post<ChangeAnswer>(`${path}/${id}/revert`), { invalidate: refresh });
  const changes = query.data?.changes ?? [];
  return { ...query, changes, open: changes.find((c) => c.open) ?? null, latest: changes[0] ?? null, keep, revert };
}
