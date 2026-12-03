import { useId, useMemo, useState } from "react";
import { useScriptCategories } from "../../api/hooks";
import type { Script } from "../../api/types";
import { Field, Input, Select } from "../../components/ui";
import { plural } from "../../lib/format";
import { BuiltinBadge, ScriptDescription } from "./parts";
import { formatSeconds, groupScripts, PLATFORM_NAMES, scriptMatches, scriptOptionLabel, SHELL_NAMES, SHELL_PLATFORM } from "./scriptText";

/** From this many scripts on, the picker has a field to narrow them by typing. */
export const SEARCH_FROM = 8;

/**
 * Chooses one script from those given: the Run dialog on a device's page, a scheduled task's form and an automation's
 * Run script step all use it, so a script is found the same way in each. The library has well over a hundred scripts
 * for a platform, so the list is in groups (the person's favourites first, then by category in the library's order,
 * then their own scripts without one) and typing narrows it. Each option says whether the script is built in, and its
 * platform where the scripts offered are for more than one; under the list, the chosen script says what it does and
 * which arguments it takes.
 */
export function ScriptPicker({ scripts, value, onChange, label = "Script", required, error, hint, disabled, withPlatform = false, current, placeholder = "Choose…", id }: {
  scripts: Script[];
  value: string;
  onChange: (id: string) => void;
  label?: string;
  required?: boolean;
  error?: string | null;
  hint?: string;
  disabled?: boolean;
  /** The scripts are for more than one platform (nothing fixes the device): each option names its own. */
  withPlatform?: boolean;
  /** The script already chosen, when it is no longer among those offered: it stays an option under this name. */
  current?: { id: string; name: string };
  placeholder?: string;
  id?: string;
}) {
  const own = useId();
  const selectId = id ?? own;
  const categories = useScriptCategories();
  const [typed, setTyped] = useState("");
  const searchable = scripts.length >= SEARCH_FROM;
  // The chosen script stays in the list whatever is typed, so that the field never shows another one.
  const shown = useMemo(() => (typed.trim() ? scripts.filter((s) => s.id === value || scriptMatches(s, typed)) : scripts), [scripts, typed, value]);
  const groups = useMemo(() => groupScripts(shown, categories.items), [shown, categories.items]);
  const chosen = scripts.find((s) => s.id === value);
  const stale = current && current.id === value && !chosen ? current : undefined;

  return (
    <Field label={label} htmlFor={selectId} required={required} error={error} hint={hint}>
      {searchable && (
        <Input
          type="search"
          value={typed}
          onChange={(e) => setTyped(e.target.value)}
          aria-label={`Narrow the list of ${plural(scripts.length, "script")}`}
          placeholder="Type to narrow the list"
          disabled={disabled}
          className="mb-1.5"
        />
      )}
      <Select id={selectId} value={value} onChange={(e) => onChange(e.target.value)} required={required} disabled={disabled} aria-invalid={error ? true : undefined}>
        <option value="">{typed.trim() && shown.length === 0 ? "No script matches what you typed" : placeholder}</option>
        {stale && <option value={stale.id}>{stale.name}</option>}
        {groups.map((g) => (
          <optgroup key={g.label} label={g.label}>
            {g.scripts.map((s) => (
              <option key={s.id} value={s.id}>
                {scriptOptionLabel(s, withPlatform)}
              </option>
            ))}
          </optgroup>
        ))}
      </Select>
      {searchable && typed.trim() !== "" && (
        <p className="mt-1 text-xs text-muted" role="status">
          {shown.length === 0 ? "No script matches." : `${plural(shown.length, "script")} of ${scripts.length} in the list.`}
        </p>
      )}
      {chosen && <ChosenScript script={chosen} />}
    </Field>
  );
}

/** What the chosen script is: built in or not, where and how it runs, and its description with the arguments it takes. */
function ChosenScript({ script }: { script: Script }) {
  return (
    <div className="mt-2 flex flex-col gap-1.5">
      <p className="text-xs text-muted">
        {script.builtin && <BuiltinBadge className="mr-1.5" />}
        {PLATFORM_NAMES[SHELL_PLATFORM[script.shell]] ?? "Unknown platform"} · {SHELL_NAMES[script.shell] ?? script.shell}, stops after {formatSeconds(script.timeoutSeconds)}.
      </p>
      <ScriptDescription text={script.description} className="text-muted" />
    </div>
  );
}
