import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, Card } from "../../../../../components/ui";
import type { VmDetail } from "../types";
import { CheckField, NumberField, toInt } from "./fields";
import { FormCard } from "./FormCard";

const MIB = 1024 * 1024;

interface Draft {
  dynamic: boolean;
  startup: string;
  minimum: string;
  maximum: string;
  buffer: string;
  priority: string;
}

/**
 * The memory rules Hyper-V holds, stated for a person: sizes in steps of 2 MiB and at least 32 MiB, and with dynamic memory the
 * minimum is not above the startup size, which is not above the maximum. Null when the values fit.
 */
export function memoryProblem(d: { dynamic: boolean; startup: number | null; minimum: number | null; maximum: number | null; buffer: number | null; priority: number | null }): string | null {
  const sizes = d.dynamic ? [d.startup, d.minimum, d.maximum] : [d.startup];
  if (sizes.some((s) => s === null)) return "Memory sizes are whole numbers of MiB.";
  if (sizes.some((s) => (s as number) % 2 !== 0)) return "Memory sizes are in steps of 2 MiB.";
  if (sizes.some((s) => (s as number) < 32)) return "Memory sizes are at least 32 MiB.";
  if (d.dynamic) {
    if ((d.minimum as number) > (d.startup as number)) return "The minimum cannot be above the startup size.";
    if ((d.startup as number) > (d.maximum as number)) return "The startup size cannot be above the maximum.";
    if (d.buffer === null || d.buffer < 5 || d.buffer > 2000) return "The buffer is 5 to 2000 percent.";
  }
  if (d.priority === null || d.priority < 0 || d.priority > 100) return "The weight is 0 to 100.";
  return null;
}

/** Static or dynamic memory, its sizes and its weight against the host's other virtual machines. */
export function MemoryCard({ device, vm, blocked }: { device: Device; vm: VmDetail; blocked: string | null }) {
  const [edit, setEdit] = useState<Partial<Draft>>({});
  const m = vm.memory;
  if (!m) {
    return (
      <Card title="Memory">
        <Alert tone="warn">Hyper-V did not report this virtual machine's memory.</Alert>
      </Card>
    );
  }
  const base: Draft = {
    dynamic: m.dynamic, startup: String(Math.round(m.startup / MIB)), minimum: String(Math.round(m.minimum / MIB)), maximum: String(Math.round(m.maximum / MIB)),
    buffer: String(m.buffer), priority: String(m.priority),
  };
  const d: Draft = { ...base, ...edit };
  const set = <K extends keyof Draft>(k: K) => (v: Draft[K]) => setEdit((e) => ({ ...e, [k]: v }));
  const n = { startup: toInt(d.startup), minimum: toInt(d.minimum), maximum: toInt(d.maximum), buffer: toInt(d.buffer), priority: toInt(d.priority) };

  const changes: Record<string, unknown> = {};
  if (d.dynamic !== base.dynamic) changes.dynamic = d.dynamic;
  if (d.startup !== base.startup && n.startup !== null) changes.startupMb = n.startup;
  if (d.dynamic && d.minimum !== base.minimum && n.minimum !== null) changes.minimumMb = n.minimum;
  if (d.dynamic && d.maximum !== base.maximum && n.maximum !== null) changes.maximumMb = n.maximum;
  if (d.dynamic && d.buffer !== base.buffer && n.buffer !== null) changes.buffer = n.buffer;
  if (d.priority !== base.priority && n.priority !== null) changes.priority = n.priority;
  // Turning dynamic memory on needs its range in the same request: Hyper-V checks the minimum and the maximum against the startup size.
  if (d.dynamic && !base.dynamic) Object.assign(changes, { minimumMb: n.minimum, maximumMb: n.maximum });

  return (
    <FormCard
      device={device}
      vm={vm}
      title="Memory"
      action="hyperv.vm_set_memory"
      what="the memory"
      changes={changes}
      invalid={memoryProblem({ dynamic: d.dynamic, ...n })}
      blocked={blocked}
      onSaved={() => setEdit({})}
    >
      <CheckField label="Dynamic memory: Hyper-V gives the guest what it needs between a minimum and a maximum" field="memory.dynamic" vm={vm} checked={d.dynamic} onChange={set("dynamic")} blocked={blocked} />
      <div className="grid gap-4 sm:grid-cols-2">
        <NumberField label={d.dynamic ? "Startup memory" : "Memory"} unit="MiB" field="memory.startup" vm={vm} value={d.startup} onChange={set("startup")} blocked={blocked} min={32} step={2} />
        {d.dynamic && <NumberField label="Minimum" unit="MiB" field="memory.minimum" vm={vm} value={d.minimum} onChange={set("minimum")} blocked={blocked} min={32} step={2} />}
        {d.dynamic && <NumberField label="Maximum" unit="MiB" field="memory.maximum" vm={vm} value={d.maximum} onChange={set("maximum")} blocked={blocked} min={32} step={2} />}
        {d.dynamic && <NumberField label="Buffer" unit="percent" field="memory.buffer" vm={vm} value={d.buffer} onChange={set("buffer")} blocked={blocked} min={5} max={2000} />}
        <NumberField label="Weight" field="memory.priority" vm={vm} value={d.priority} onChange={set("priority")} blocked={blocked} min={0} max={100} />
      </div>
    </FormCard>
  );
}
