import type { ReactNode } from "react";
import { SelectField, TextField } from "../../../../../components/ui";
import { maybeHint, offReason, type LiveField } from "./liveRules";
import type { VmDetail } from "../types";

type Vm = Pick<VmDetail, "state">;

/**
 * A number the form edits as text (an empty box is not a number). `field` is the live rule that decides whether the box is open while the VM
 * runs: a field that needs the VM off is disabled with Turn the VM off to change this, one that Hyper-V allows in some cases says which.
 */
export function NumberField({ label, field, vm, value, onChange, blocked, min, max, step, unit }: {
  label: string;
  field: LiveField;
  vm: Vm;
  value: string;
  onChange: (v: string) => void;
  blocked: string | null;
  min?: number;
  max?: number;
  step?: number;
  unit?: string;
}) {
  const off = offReason(field, vm);
  return (
    <TextField
      label={unit ? `${label} (${unit})` : label}
      type="number"
      inputMode="numeric"
      value={value}
      min={min}
      max={max}
      step={step}
      disabled={blocked !== null || off !== null}
      title={blocked ?? off ?? undefined}
      hint={off ?? maybeHint(field, vm) ?? undefined}
      onChange={(e) => onChange(e.target.value)}
    />
  );
}

/** A choice from a short list, with its live rule. */
export function ChoiceField({ label, field, vm, value, onChange, blocked, options }: {
  label: string;
  field: LiveField;
  vm: Vm;
  value: string;
  onChange: (v: string) => void;
  blocked: string | null;
  options: readonly (readonly [value: string, text: string])[];
}) {
  const off = offReason(field, vm);
  return (
    <SelectField label={label} value={value} disabled={blocked !== null || off !== null} title={blocked ?? off ?? undefined} hint={off ?? undefined} onChange={(e) => onChange(e.target.value)}>
      {options.map(([v, text]) => (
        <option key={v} value={v}>
          {text}
        </option>
      ))}
    </SelectField>
  );
}

/** A check box with its live rule. */
export function CheckField({ label, field, vm, checked, onChange, blocked }: {
  label: ReactNode;
  field: LiveField;
  vm: Vm;
  checked: boolean;
  onChange: (v: boolean) => void;
  blocked: string | null;
}) {
  const off = offReason(field, vm);
  return (
    <div className="flex flex-col gap-1">
      <label className="flex items-center gap-2 text-sm" title={blocked ?? off ?? undefined}>
        <input type="checkbox" className="size-4" checked={checked} disabled={blocked !== null || off !== null} onChange={(e) => onChange(e.target.checked)} />
        <span>{label}</span>
      </label>
      {off && <p className="text-xs text-muted">{off}</p>}
    </div>
  );
}

/** A whole number from a box's text, or null when it is empty or not a whole number. */
export function toInt(text: string): number | null {
  const t = text.trim();
  return /^-?\d+$/.test(t) ? Number(t) : null;
}
