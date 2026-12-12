import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Card } from "../../../../../components/ui";
import type { VmDetail } from "../types";
import { CheckField, NumberField, toInt } from "./fields";
import { FormCard } from "./FormCard";

interface Draft {
  count: string;
  reserve: string;
  maximum: string;
  weight: string;
  compatibility: boolean;
  nested: boolean;
}

/** How many processors the VM has and how much of the host's it may use. */
export function ProcessorCard({ device, vm, blocked }: { device: Device; vm: VmDetail; blocked: string | null }) {
  const [edit, setEdit] = useState<Partial<Draft>>({});
  const p = vm.processor;
  if (!p) {
    return (
      <Card title="Processor">
        <Alert tone="warn">Hyper-V did not report this virtual machine's processor.</Alert>
      </Card>
    );
  }
  const base: Draft = { count: String(p.count), reserve: String(p.reserve), maximum: String(p.maximum), weight: String(p.weight), compatibility: p.compatibility, nested: p.exposeVirtualization };
  const d: Draft = { ...base, ...edit };
  const set = <K extends keyof Draft>(k: K) => (v: Draft[K]) => setEdit((e) => ({ ...e, [k]: v }));
  const n = { count: toInt(d.count), reserve: toInt(d.reserve), maximum: toInt(d.maximum), weight: toInt(d.weight) };

  const changes: Record<string, unknown> = {};
  if (d.count !== base.count && n.count !== null) changes.count = n.count;
  if (d.reserve !== base.reserve && n.reserve !== null) changes.reserve = n.reserve;
  if (d.maximum !== base.maximum && n.maximum !== null) changes.maximum = n.maximum;
  if (d.weight !== base.weight && n.weight !== null) changes.weight = n.weight;
  if (d.compatibility !== base.compatibility) changes.compatibility = d.compatibility;
  if (d.nested !== base.nested) changes.nested = d.nested;

  let invalid: string | null = null;
  if (n.count === null || n.count < 1 || n.count > 240) invalid = "The processor count is 1 to 240.";
  else if (n.reserve === null || n.reserve < 0 || n.reserve > 100) invalid = "The reserve is 0 to 100 percent.";
  else if (n.maximum === null || n.maximum < 1 || n.maximum > 100) invalid = "The limit is 1 to 100 percent.";
  else if (n.weight === null || n.weight < 1 || n.weight > 10000) invalid = "The weight is 1 to 10000.";
  else if (n.reserve > n.maximum) invalid = "The reserve cannot be above the limit.";

  return (
    <FormCard device={device} vm={vm} title="Processor" action="hyperv.vm_set_processor" what="the processor" changes={changes} invalid={invalid} blocked={blocked} onSaved={() => setEdit({})}>
      <div className="grid gap-4 sm:grid-cols-2">
        <NumberField label="Processors" field="processor.count" vm={vm} value={d.count} onChange={set("count")} blocked={blocked} min={1} max={240} />
        <NumberField label="Weight" field="processor.weight" vm={vm} value={d.weight} onChange={set("weight")} blocked={blocked} min={1} max={10000} />
        <NumberField label="Reserve" unit="percent" field="processor.reserve" vm={vm} value={d.reserve} onChange={set("reserve")} blocked={blocked} min={0} max={100} />
        <NumberField label="Limit" unit="percent" field="processor.maximum" vm={vm} value={d.maximum} onChange={set("maximum")} blocked={blocked} min={1} max={100} />
      </div>
      <div className="flex flex-col gap-2">
        <CheckField label="Allow moving to a host with other processors" field="processor.compatibility" vm={vm} checked={d.compatibility} onChange={set("compatibility")} blocked={blocked} />
        <CheckField label="Let the guest run its own virtual machines (nested virtualization)" field="processor.nested" vm={vm} checked={d.nested} onChange={set("nested")} blocked={blocked} />
      </div>
    </FormCard>
  );
}
