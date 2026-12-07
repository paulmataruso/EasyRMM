import { useEffect, useId, useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import { errorMessage } from "../api/client";
import { cx, Field, Input } from "./ui";

/** What a search gives back to the combobox. note and disabled are shown under the list. */
export interface ComboboxResult<T> {
  items: T[];
  note?: string;
  /** The lookup is turned off: no list, only the note. */
  disabled?: boolean;
}

type Status = "idle" | "loading" | "ready" | "error";

/**
 * A text field that suggests as you type (ARIA 1.2 combobox with a listbox). What is typed is the value: a value that
 * is not among the suggestions is kept, so a search that fails or finds nothing never blocks the field. The search
 * runs after a pause, from a minimum number of characters, and an older request is aborted when a newer one starts.
 */
export function AsyncCombobox<T>({
  label, value, onChange, onPick, search, itemId, renderItem, minChars = 2, delayMs = 300, required, hint, error, placeholder,
  maxLength, className, footer, noun = "matches",
}: {
  label: ReactNode;
  value: string;
  onChange: (value: string) => void;
  /** An item was chosen; the value is already set to itemId(item). */
  onPick?: (item: T) => void;
  search: (q: string, signal: AbortSignal) => Promise<ComboboxResult<T>>;
  itemId: (item: T) => string;
  renderItem: (item: T) => ReactNode;
  minChars?: number;
  delayMs?: number;
  required?: boolean;
  hint?: ReactNode;
  error?: string | null;
  placeholder?: string;
  maxLength?: number;
  className?: string;
  /** Under the field, always shown. */
  footer?: ReactNode;
  noun?: string;
}) {
  const inputId = useId();
  const listId = useId();
  const [open, setOpen] = useState(false);
  const [status, setStatus] = useState<Status>("idle");
  const [result, setResult] = useState<ComboboxResult<T>>({ items: [] });
  const [failure, setFailure] = useState("");
  const [active, setActive] = useState(-1);
  // The value a pick has just set must not start another search.
  const picked = useRef<string | null>(null);
  const searchRef = useRef(search);
  searchRef.current = search;

  const q = value.trim();
  useEffect(() => {
    if (picked.current === value) return;
    picked.current = null;
    if (q.length < minChars) {
      setStatus("idle");
      setResult({ items: [] });
      return;
    }
    setStatus("loading");
    const ctl = new AbortController();
    const timer = setTimeout(() => {
      searchRef.current(q, ctl.signal).then(
        (r) => {
          if (ctl.signal.aborted) return;
          setResult(r);
          setActive(-1);
          setStatus("ready");
        },
        (e: unknown) => {
          if (ctl.signal.aborted) return;
          setFailure(errorMessage(e));
          setStatus("error");
        },
      );
    }, delayMs);
    return () => {
      clearTimeout(timer);
      ctl.abort();
    };
  }, [q, value, minChars, delayMs]);

  const shown = open && q.length >= minChars && picked.current !== value;
  const items = status === "ready" && !result.disabled ? result.items : [];
  const expanded = shown && items.length > 0;
  const optionId = (i: number) => `${listId}-${i}`;

  function choose(item: T) {
    const id = itemId(item);
    picked.current = id;
    onChange(id);
    onPick?.(item);
    setOpen(false);
    setActive(-1);
  }

  function onKeyDown(e: KeyboardEvent<HTMLInputElement>) {
    if (e.key === "Escape") {
      if (open) {
        e.preventDefault();
        e.stopPropagation();
        setOpen(false);
      }
      return;
    }
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      if (items.length === 0) return;
      e.preventDefault();
      setOpen(true);
      const down = e.key === "ArrowDown";
      setActive((a) => (down ? (a + 1) % items.length : a <= 0 ? items.length - 1 : a - 1));
      return;
    }
    if (e.key === "Enter" && expanded && active >= 0) {
      e.preventDefault();
      const item = items[active];
      if (item !== undefined) choose(item);
    }
  }

  let message: ReactNode = null;
  if (shown) {
    if (status === "loading") message = "Searching…";
    else if (status === "error") message = `${failure} You can still type the ID.`;
    else if (status === "ready" && result.disabled) message = result.note || "Searching is turned off.";
    else if (status === "ready" && items.length === 0) message = `No ${noun} for “${q}”. You can still use what you typed.`;
  }

  return (
    <Field label={label} hint={hint} error={error} htmlFor={inputId} required={required} className={className}>
      <Input
        id={inputId}
        role="combobox"
        aria-expanded={expanded}
        aria-controls={listId}
        aria-autocomplete="list"
        aria-activedescendant={expanded && active >= 0 ? optionId(active) : undefined}
        aria-invalid={error ? true : undefined}
        value={value}
        onChange={(e) => {
          onChange(e.target.value);
          setOpen(true);
        }}
        onFocus={() => setOpen(true)}
        onBlur={() => setOpen(false)}
        onKeyDown={onKeyDown}
        required={required}
        maxLength={maxLength}
        placeholder={placeholder}
        spellCheck={false}
        autoCapitalize="off"
        autoComplete="off"
        className="font-mono"
      />
      <ul
        id={listId}
        role="listbox"
        aria-label="Suggestions"
        hidden={!expanded}
        className="max-h-64 divide-y divide-line overflow-y-auto rounded-md border border-line bg-surface"
      >
        {expanded &&
          items.map((item, i) => (
            <li
              key={itemId(item) + i}
              id={optionId(i)}
              role="option"
              aria-selected={i === active}
              // mousedown, not click: the input's blur would close the list first.
              onMouseDown={(e) => {
                e.preventDefault();
                choose(item);
              }}
              onMouseMove={() => setActive(i)}
              className={cx("cursor-pointer px-3 py-2 text-sm", i === active && "bg-hover")}
            >
              {renderItem(item)}
            </li>
          ))}
      </ul>
      <div role="status" aria-live="polite" className="text-xs text-subtle">
        {message}
        {shown && status === "ready" && result.note && !result.disabled && <span className="block">{result.note}</span>}
      </div>
      {footer}
    </Field>
  );
}
