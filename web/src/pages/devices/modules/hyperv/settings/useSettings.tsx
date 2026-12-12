import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { ReactNode } from "react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";
import type { VmDetail } from "../types";

/** Why a VM's settings cannot be changed now, or null: the person's rights, the VM's kind, or an offline computer. */
export function useSettingsBlock(device: Device, vm: VmDetail): string | null {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  // The same read as the detail page's: its answer is in the cache, and says whether the computer checks in.
  const read = useWinmodRead<VmDetail>(device.id, "hyperv.vm_get", { vmId: vm.id });
  if (!canAt("hyperv.manage", at)) return "You may view these settings but not change them.";
  if (vm.clustered) return "This virtual machine is clustered. Manage it in Failover Cluster Manager.";
  if (vm.shielded) return "This virtual machine is shielded. EasyRMM does not change it.";
  if (vm.incomplete) return "Creation of this virtual machine was interrupted, so its settings cannot be changed.";
  if (read.data?.offline === true) return OFFLINE_REASON;
  return null;
}

/** Whether the person may also run the actions that need `hyperv.destroy` (the TPM off, the version upgrade). */
export function useCanDestroy(device: Device): boolean {
  const { canAt } = useAuth();
  return canAt("hyperv.destroy", { organizationId: device.organizationId, siteId: device.siteId });
}

export interface SettingsRequest {
  action: string;
  vm: { id: string; name: string };
  params?: Record<string, unknown>;
  /** The risk tier of the action (ADR-0076): 2 and 3 send the typed confirmation. */
  tier: 1 | 2 | 3;
}

/** Runs one settings action for one VM; a refusal comes back as the plain sentence of the refusal table. */
export function useSettingsRun(device: Device) {
  const client = useQueryClient();
  return useMutation<unknown, Error, SettingsRequest>({
    mutationFn: async ({ action, vm, params, tier }) => {
      const out = await runWinmod<unknown>(device.id, action, { vmId: vm.id, vmName: vm.name, ...params }, tier > 1 ? confirmText(action, vm.name) : undefined);
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}

/** A tier 2 or 3 settings change: the VM's name typed to confirm, the answer of Hyper-V as a toast, the refusal in the dialog. */
export function ChangeDialog({ device, vm, action, tier, params, title, confirmLabel, tone, children, onClose, onDone }: {
  device: Device;
  vm: { id: string; name: string };
  action: string;
  tier: 2 | 3;
  params?: Record<string, unknown>;
  title: string;
  confirmLabel: string;
  tone?: "primary" | "danger";
  children?: ReactNode;
  onClose: () => void;
  onDone?: () => void;
}) {
  const run = useSettingsRun(device);
  const toast = useToast();
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={title}
      confirmLabel={confirmLabel}
      tone={tone ?? "primary"}
      confirmText={vm.name}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { action, vm, params, tier },
          {
            onSuccess: () => {
              toast.success(`${vm.name}: done.`);
              onDone?.();
              onClose();
            },
          },
        )
      }
    >
      {children}
    </ConfirmDialog>
  );
}
