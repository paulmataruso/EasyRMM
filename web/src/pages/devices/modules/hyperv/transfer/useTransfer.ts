import { useRef } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { runWinmod } from "../../winmod";
import { HYPERV_REFUSALS } from "../refusals";
import type { HvStatus, VmDetail } from "../types";
import type { ShareChecked } from "./incompat";
import { useWinmodRead } from "../../winmod";

/** Refusals whose own words add the reason to the table's sentence (which rule an address broke, what the server answered). */
const WITH_REASON = new Set(["url_refused", "url_unreachable", "share_path_refused", "share_manifest_invalid", "import_size_mismatch", "import_hash_mismatch", "vhd_invalid"]);

/** The sentence for a refusal. `exists` keeps the script's own words: they say which of several things already exists. */
export function transferText(f: { code: string; message: string }): string {
  if ((f.code === "exists" || f.code === "folder_missing") && f.message.trim()) return f.message.trim();
  const table = HYPERV_REFUSALS[f.code] ?? f.message;
  if (WITH_REASON.has(f.code) && f.message.trim() && f.message.trim() !== table) return `${table} (${f.message.trim()})`;
  return table;
}

/**
 * Runs one transfer action. Its operation ID is made when the dialog opens and a new one after any refusal, so a second click
 * never starts the work twice and a corrected request is a new one (contract section 4).
 */
export function useTransferRun<T = unknown>(device: Device, action: string) {
  const client = useQueryClient();
  const opId = useRef(crypto.randomUUID());
  return useMutation<T, Error, { params: Record<string, unknown>; confirm?: string }>({
    mutationFn: async ({ params, confirm }) => {
      const out = await runWinmod<T>(device.id, action, { ...params, opId: opId.current }, confirm);
      // The code goes with the sentence: a dialog answers some refusals with an option of its own (folder_missing).
      if (out.failure) throw Object.assign(new Error(transferText(out.failure)), { code: out.failure.code });
      if (out.lost) throw new Error(out.lost);
      return out.data as T;
    },
    onError: () => {
      opId.current = crypto.randomUUID();
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}

/** Reads what an export on a share holds. A read: it has no operation ID. */
export function useShareCheck(device: Device) {
  return useMutation<ShareChecked, Error, { path: string; shareDeviceId: string }>({
    mutationFn: async (params) => {
      const out = await runWinmod<ShareChecked>(device.id, "hyperv.import_share_check", params);
      if (out.failure) throw new Error(transferText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data as ShareChecked;
    },
  });
}

/** What an export or a move writes, at most: the disk files and a running machine's memory. The script works out its own and reserves the larger. */
export function estimateMb(vm: Pick<VmDetail, "disks" | "memoryAssigned"> | null | undefined): number {
  if (!vm) return 0;
  const bytes = vm.disks.reduce((n, d) => n + (d.vhd?.fileSizeBytes ?? 0), 0) + (vm.memoryAssigned ?? 0);
  return Math.ceil(bytes / 2 ** 20);
}

/** The free space of the volume a path is on, from the host's last status read; null when it is not known. */
export function useFreeBytes(device: Device, path: string): number | null {
  const status = useWinmodRead<HvStatus>(device.id, "hyperv.status", {});
  const letter = /^[A-Za-z]:/.exec(path)?.[0]?.toLowerCase();
  if (!letter) return null;
  const vol = status.data?.data?.volumes.find((v) => v.path.toLowerCase().startsWith(letter));
  return vol ? vol.freeBytes : null;
}

/** The VM's detail, read for its size. */
export function useVmSize(device: Device, vmId: string): number {
  const detail = useWinmodRead<VmDetail>(device.id, "hyperv.vm_get", { vmId });
  return estimateMb(detail.data?.data);
}
