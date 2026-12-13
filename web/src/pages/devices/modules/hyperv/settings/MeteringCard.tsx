import type { Device } from "../../../../../api/types";
import { useToast } from "../../../../../components/Toast";
import { Badge, Button, Card } from "../../../../../components/ui";
import type { VmDetail } from "../types";
import { useSettingsRun } from "./useSettings";

const MODES = {
  enable: "Resource metering is on.",
  disable: "Resource metering is off.",
  reset: "The counters start again from zero.",
} as const;

/** Resource metering: Hyper-V counts the VM's use of processor, memory, disk and network. A routine change, so no typed confirmation. */
export function MeteringCard({ device, vm, blocked }: { device: Device; vm: VmDetail; blocked: string | null }) {
  const run = useSettingsRun(device);
  const toast = useToast();
  const go = (mode: keyof typeof MODES) =>
    run.mutate({ action: "hyperv.vm_metering_set", vm, params: { mode }, tier: 1 }, { onSuccess: () => toast.success(`${vm.name}: ${MODES[mode]}`) });
  const resetWhy = blocked ?? (vm.metering ? undefined : "Turn metering on first.");
  return (
    <Card title="Resource metering">
      <div className="flex flex-col gap-3">
        <div className="flex items-center gap-3 text-sm">
          <span>Metering</span>
          <Badge tone={vm.metering ? "ok" : "neutral"}>{vm.metering ? "On" : "Off"}</Badge>
        </div>
        <p className="text-xs text-muted">Hyper-V counts the processor, memory, disk and network the virtual machine uses, for a usage report. It changes while the virtual machine runs.</p>
        <div className="flex flex-wrap gap-2">
          <Button
            size="sm"
            loading={run.isPending}
            disabled={blocked !== null}
            title={blocked ?? undefined}
            onClick={() => go(vm.metering ? "disable" : "enable")}
          >
            {vm.metering ? "Turn off" : "Turn on"}
          </Button>
          <Button size="sm" loading={run.isPending} disabled={resetWhy !== undefined} title={resetWhy} onClick={() => go("reset")}>
            Reset the counters
          </Button>
        </div>
        {run.error && <p className="text-sm text-danger">{run.error.message}</p>}
      </div>
    </Card>
  );
}
