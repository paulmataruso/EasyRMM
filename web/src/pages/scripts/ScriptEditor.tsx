import { useId, useLayoutEffect, useRef, useState, type KeyboardEvent, type TextareaHTMLAttributes } from "react";
import type { Shell } from "../../api/types";
import { Textarea } from "../../components/ui";
import { expand, suggest, type CompletionItem, type CompletionType, type Suggestions } from "./completions";

const ICONS: Record<CompletionType, { glyph: string; name: string }> = {
  command: { glyph: "ƒ", name: "Command" },
  variable: { glyph: "$", name: "Variable" },
  snippet: { glyph: "{}", name: "Snippet" },
};

type Props = Omit<TextareaHTMLAttributes<HTMLTextAreaElement>, "value" | "onChange"> & {
  shell: Shell;
  value: string;
  onValueChange: (value: string) => void;
};

/**
 * The script editor: a plain textarea with completions for the shell's
 * commands, variables and snippets. They come from bundled word lists, with no
 * request to the server. Typing opens the list, Ctrl+Space opens it on demand,
 * Tab accepts, Escape closes. Tab still moves focus while the list is closed.
 */
export function ScriptEditor({ shell, value, onValueChange, onKeyDown, onBlur, ...rest }: Props) {
  const listId = useId();
  const ref = useRef<HTMLTextAreaElement>(null);
  const [open, setOpen] = useState<Suggestions | null>(null);
  const [active, setActive] = useState(0);
  const caretAfter = useRef<number | null>(null);

  // Put the caret where an accepted completion says, once the new text is in.
  useLayoutEffect(() => {
    if (caretAfter.current !== null && ref.current) {
      ref.current.setSelectionRange(caretAfter.current, caretAfter.current);
      caretAfter.current = null;
    }
  }, [value]);

  const show = (text: string, caret: number, explicit: boolean) => {
    const s = suggest(shell, text, caret, explicit);
    setOpen(s.items.length > 0 ? s : null);
    setActive(0);
  };

  const accept = (item: CompletionItem) => {
    const el = ref.current;
    if (!open || !el) return;
    const caret = el.selectionStart;
    const lineStart = value.lastIndexOf("\n", open.from - 1) + 1;
    const indent = /^[ \t]*/.exec(value.slice(lineStart, open.from))?.[0] ?? "";
    const { text, caret: at } = expand(item, indent);
    caretAfter.current = open.from + at;
    onValueChange(value.slice(0, open.from) + text + value.slice(caret));
    setOpen(null);
  };

  const keys = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    onKeyDown?.(e);
    if (e.defaultPrevented) return;
    if (e.key === " " && e.ctrlKey) {
      e.preventDefault();
      show(value, e.currentTarget.selectionStart, true);
      return;
    }
    if (!open) return;
    if (e.key === "Tab" && !e.shiftKey && !e.ctrlKey && !e.altKey) {
      e.preventDefault();
      const item = open.items[active];
      if (item) accept(item);
    } else if (e.key === "Escape") {
      e.preventDefault();
      e.stopPropagation();
      setOpen(null);
    } else if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      const n = open.items.length;
      setActive((a) => (a + (e.key === "ArrowDown" ? 1 : n - 1)) % n);
    }
  };

  return (
    <div className="relative">
      <Textarea
        {...rest}
        ref={ref}
        value={value}
        onChange={(e) => {
          onValueChange(e.target.value);
          show(e.target.value, e.target.selectionStart, false);
        }}
        onKeyDown={keys}
        onBlur={(e) => {
          setOpen(null);
          onBlur?.(e);
        }}
        aria-autocomplete="list"
        aria-controls={open ? listId : undefined}
        aria-activedescendant={open ? `${listId}-${active}` : undefined}
      />
      {open && (
        <ul
          id={listId}
          role="listbox"
          aria-label="Completions"
          className="absolute left-3 top-full z-20 mt-1 max-h-56 w-80 max-w-[calc(100%-1.5rem)] overflow-auto rounded-md border border-line bg-surface py-1 text-xs shadow-lg"
        >
          {open.items.map((c, i) => (
            <li
              key={`${c.type}:${c.label}`}
              id={`${listId}-${i}`}
              role="option"
              aria-selected={i === active}
              // The textarea keeps focus: a click must not blur it before it is handled.
              onMouseDown={(e) => {
                e.preventDefault();
                accept(c);
              }}
              onMouseEnter={() => setActive(i)}
              className={`flex cursor-pointer items-baseline gap-2 px-2 py-1 ${i === active ? "bg-hover" : ""}`}
            >
              <span aria-label={ICONS[c.type].name} title={ICONS[c.type].name} className="w-5 shrink-0 text-center font-mono text-muted">
                {ICONS[c.type].glyph}
              </span>
              <span className="truncate font-mono">{c.label}</span>
              <span className="ml-auto truncate text-muted">{c.detail}</span>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}
