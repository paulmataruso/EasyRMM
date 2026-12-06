import { useState } from "react";
import { Input, SelectField } from "../ui";

export interface Choice {
  value: string;
  label: string;
}

/**
 * A drop-down of what the computer or the product offers, with "Other…" for a value that is not in the list (a service
 * the list was too short for, a type by number). The same SelectField as every other form of the console.
 */
export function ChoiceField({
  label,
  value,
  onChange,
  choices,
  other,
  hint,
  error,
  className,
  anyLabel,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  choices: Choice[];
  /** Offer "Other…" and a text box. */
  other?: boolean;
  hint?: string;
  error?: string | null;
  className?: string;
  /** The empty value's label ("Any"); left out when the field has no empty value. */
  anyLabel?: string;
}) {
  const known = value === "" ? anyLabel !== undefined : choices.some((c) => c.value === value);
  const [typing, setTyping] = useState(false);
  const custom = !!other && (typing || !known);
  return (
    <div className={className}>
      <SelectField
        label={label}
        hint={custom ? undefined : hint}
        error={custom ? undefined : error}
        value={custom ? "__other" : value}
        onChange={(e) => {
          if (e.target.value === "__other") {
            setTyping(true);
            return;
          }
          setTyping(false);
          onChange(e.target.value);
        }}
      >
        {anyLabel !== undefined && <option value="">{anyLabel}</option>}
        {choices.map((c) => (
          <option key={c.value} value={c.value}>
            {c.label}
          </option>
        ))}
        {other && <option value="__other">Other…</option>}
      </SelectField>
      {custom && (
        <div className="mt-1.5">
          <Input aria-label={`${label}, other value`} value={value} onChange={(e) => onChange(e.target.value)} />
          {(hint || error) && <p className={error ? "mt-1 text-xs text-danger" : "mt-1 text-xs text-subtle"}>{error ?? hint}</p>}
        </div>
      )}
    </div>
  );
}
