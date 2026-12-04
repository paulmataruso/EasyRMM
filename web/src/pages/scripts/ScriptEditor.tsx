import { useId, useLayoutEffect, useRef, useState, type KeyboardEvent, type TextareaHTMLAttributes } from "react";
import type { Shell } from "../../api/types";
import { Textarea } from "../../components/ui";
import { completeOnTab, expand, suggest, type CompletionItem, type CompletionType, type Suggestions } from "./completions";
import { indentEdit } from "./completions/indent";

const ICONS: Record<CompletionType, { glyph: string; name: string }> = {
  command: { glyph: "ƒ", name: "Command" },
  variable: { glyph: "$", name: "Variable" },
  snippet: { glyph: "{}", name: "Snippet" },
  local: { glyph: "•", name: "In this script" },
};

type Props = Omit<TextareaHTMLAttributes<HTMLTextAreaElement>, "value" | "onChange"> & {
  shell: Shell;
  value: string;
  onValueChange: (value: string) => void;
};

/**
 * The script editor: a plain textarea with completions for the shell's
 * commands, variables and snippets. They come from bundled word lists, with no
 * request to the server. Typing opens the list and Ctrl+Space opens it on
 * demand. Tab completes the word before the caret like a shell: one match is
 * inserted, several extend to what they share or open the list, and with
 * the list open it accepts the chosen item. With nothing to complete, Tab
 * indents and Shift+Tab outdents. Escape closes the list; Escape and then Tab
 * leaves the editor, so the keyboard is never trapped.
 */
export function ScriptEditor({ shell, value, onValueChange, onKeyDown, onBlur, ...rest }: Props) {
  const listId = useId();
  const ref = useRef<HTMLTextAreaElement>(null);
  const [open, setOpen] = useState<Suggestions | null>(null);
  const [active, setActive] = useState(0);
  const selectAfter = useRef<[number, number] | null>(null);
  // Set by Escape: the next Tab leaves the editor instead of indenting.
  const escaped = useRef(false);

  // Put the caret where an edit says, once the new text is in.
  useLayoutEffect(() => {
    if (selectAfter.current && ref.current) {
      ref.current.setSelectionRange(...selectAfter.current);
      selectAfter.current = null;
    }
  }, [value]);

  const edit = (next: string, start: number, end = start) => {
    selectAfter.current = [start, end];
    onValueChange(next);
  };

  const show = (text: string, caret: number, explicit: boolean) => {
    const s = suggest(shell, text, caret, explicit);
    setOpen(s.items.length > 0 ? s : null);
    setActive(0);
  };

  const accept = (item: CompletionItem, at: Suggestions | null = open) => {
    const el = ref.current;
    if (!at || !el) return;
    const caret = el.selectionStart;
    const lineStart = value.lastIndexOf("\n", at.from - 1) + 1;
    const indent = /^[ \t]*/.exec(value.slice(lineStart, at.from))?.[0] ?? "";
    const { text, caret: inside } = expand(item, indent);
    edit(value.slice(0, at.from) + text + value.slice(caret), at.from + inside);
    setOpen(null);
  };

  const tab = (el: HTMLTextAreaElement, outdent: boolean) => {
    const { selectionStart: start, selectionEnd: end } = el;
    if (!outdent && start === end) {
      const r = completeOnTab(shell, value, start);
      if (r.kind === "one") {
        accept(r.item, { from: r.from, items: [] });
        return;
      }
      if (r.kind === "prefix") {
        edit(value.slice(0, r.from) + r.text + value.slice(start), r.from + r.text.length);
        return;
      }
      if (r.kind === "list") {
        setOpen(r.suggestions);
        setActive(0);
        return;
      }
    }
    const e = indentEdit(value, start, end, outdent);
    edit(e.value, e.start, e.end);
  };

  const keys = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    onKeyDown?.(e);
    if (e.defaultPrevented) return;
    const leaving = escaped.current;
    escaped.current = e.key === "Escape";
    if (e.key === " " && e.ctrlKey) {
      e.preventDefault();
      show(value, e.currentTarget.selectionStart, true);
      return;
    }
    const plainTab = e.key === "Tab" && !e.ctrlKey && !e.altKey && !e.metaKey;
    if (plainTab && leaving) return; // Escape, then Tab: let the browser move focus on.
    if (open && plainTab && !e.shiftKey) {
      e.preventDefault();
      const item = open.items[active];
      if (item) accept(item);
    } else if (plainTab) {
      e.preventDefault();
      setOpen(null);
      tab(e.currentTarget, e.shiftKey);
    } else if (!open) {
      return;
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
      <p className="mt-1 text-xs text-muted">
        Tab completes or indents; Shift+Tab outdents; Ctrl+Space lists the options. Press Escape and then Tab to leave the editor.
      </p>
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
