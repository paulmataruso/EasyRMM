import { useApi } from "../../api/hooks";
import type { UpdaterStatus } from "../../api/types";

/** An attempt that has not ended, or a held server: the page and the banner poll faster while one runs. */
export function upgrading(s: UpdaterStatus | undefined): boolean {
  return !!s && (s.held || s.attempt?.result === "running");
}

/** The updater's status (ADR-0052), polled every 5 seconds while an attempt runs and every 30 otherwise. */
export function useUpdaterStatus(enabled = true) {
  return useApi<UpdaterStatus>(enabled ? "/updater/status" : null, undefined, {
    staleTime: 4_000,
    refetchInterval: (data) => (upgrading(data) ? 5_000 : 30_000),
  });
}

/** What the updater is doing, in words an operator knows. */
const STEP_LABELS: Record<string, string> = {
  check: "Checking",
  pull: "Pulling images",
  stop: "Stopping services",
  backup: "Backing up",
  "set-up": "Setting up",
  "start-held": "Starting the new version",
  confirm: "Confirming",
  restore: "Restoring the backup",
  finished: "Finishing",
};

export function stepLabel(step: string): string {
  return STEP_LABELS[step] ?? step;
}
