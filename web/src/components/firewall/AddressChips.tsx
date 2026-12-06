import { Button, Field, Input } from "../ui";

/** Windows' address keywords. */
export const WINDOWS_ADDRESS_KEYWORDS = ["LocalSubnet", "DNS", "DHCP", "WINS", "DefaultGateway", "Internet", "Intranet"];

const split = (v: string) =>
  v
    .split(",")
    .map((x) => x.trim())
    .filter(Boolean);

/**
 * An address list (typed, comma separated) with chips that add or remove one entry: Windows' keywords, this computer's
 * own networks, the organization's management networks.
 */
export function AddressChips({
  label,
  value,
  onChange,
  keywords = [],
  networks = [],
  hint,
  error,
  placeholder = "Any",
  id,
  className,
}: {
  label: string;
  value: string;
  onChange: (v: string) => void;
  keywords?: string[];
  /** Networks to offer as chips (this computer's, the management ones). */
  networks?: string[];
  hint?: string;
  error?: string | null;
  placeholder?: string;
  id: string;
  className?: string;
}) {
  const have = split(value);
  const toggle = (c: string) => onChange((have.includes(c) ? have.filter((x) => x !== c) : [...have, c]).join(","));
  const chips = [...keywords, ...networks.filter((n) => !keywords.includes(n))];
  return (
    <Field label={label} htmlFor={id} hint={hint} error={error} className={className}>
      <Input id={id} value={value} onChange={(e) => onChange(e.target.value)} placeholder={placeholder} />
      {chips.length > 0 && (
        <div className="mt-1.5 flex flex-wrap gap-1.5" role="group" aria-label={`${label}: add or remove`}>
          {chips.map((c) => (
            <Button key={c} type="button" size="sm" variant={have.includes(c) ? "primary" : "secondary"} aria-pressed={have.includes(c)} onClick={() => toggle(c)}>
              {c}
            </Button>
          ))}
        </div>
      )}
    </Field>
  );
}
