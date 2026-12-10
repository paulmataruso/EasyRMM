import { useEffect, useId, useRef, useState, type FormEvent } from "react";
import { Check, X } from "lucide-react";
import { errorMessage } from "../../../api/client";
import { Button, Input } from "../../../components/ui";
import { lastToken } from "./captureText";
import { rpc } from "./useFrames";

interface Completion {
  field: { f: string; t?: number; n?: string }[];
}

/**
 * The display filter bar, as Wireshark's: type an expression, see at once whether it parses (sharkd checks it), pick a
 * field name from the completions, and apply it with Enter. An expression that does not parse is not applied.
 */
export function FilterBar({ id, applied, onApply }: { id: string; applied: string; onApply: (filter: string) => void }) {
  const [text, setText] = useState(applied);
  const [state, setState] = useState<{ ok: boolean; message: string } | null>(null);
  const [options, setOptions] = useState<string[]>([]);
  const list = useId();
  const seq = useRef(0);

  // A filter applied from elsewhere (a protocol chip, a field of the tree) shows here.
  useEffect(() => setText(applied), [applied]);

  useEffect(() => {
    const mine = ++seq.current;
    if (text.trim() === "") {
      setState(null);
      setOptions([]);
      return;
    }
    const timer = setTimeout(() => {
      rpc(id, "check", { filter: text })
        .then(() => mine === seq.current && setState({ ok: true, message: "The filter is valid." }))
        .catch((e: unknown) => mine === seq.current && setState({ ok: false, message: errorMessage(e) }));
      const token = lastToken(text);
      if (token.length >= 2) {
        rpc<Completion>(id, "complete", { field: token })
          .then((c) => mine === seq.current && setOptions((c.field ?? []).slice(0, 12).map((x) => x.f)))
          .catch(() => mine === seq.current && setOptions([]));
      } else setOptions([]);
    }, 300);
    return () => clearTimeout(timer);
  }, [id, text]);

  function submit(e: FormEvent) {
    e.preventDefault();
    if (text.trim() === "" || state?.ok !== false) onApply(text.trim());
  }

  function pick(field: string) {
    setText(text.slice(0, text.length - lastToken(text).length) + field);
  }

  return (
    <form onSubmit={submit} className="flex flex-col gap-1" role="search" aria-label="Display filter">
      <div className="flex items-center gap-2">
        <div className="relative min-w-0 flex-1">
          <Input
            aria-label="Display filter"
            aria-invalid={state?.ok === false}
            aria-describedby={`${list}-state`}
            list={list}
            value={text}
            onChange={(e) => setText(e.target.value)}
            placeholder="Apply a display filter, such as  ip.addr == 10.0.0.5 && tcp.port == 443"
            className={state === null ? "" : state.ok ? "border-ok" : "border-danger"}
            spellCheck={false}
            autoComplete="off"
          />
          <datalist id={list}>
            {options.map((o) => (
              <option key={o} value={text.slice(0, text.length - lastToken(text).length) + o} onClick={() => pick(o)} />
            ))}
          </datalist>
        </div>
        <Button type="submit" size="sm" variant="primary" disabled={state?.ok === false}>
          Apply
        </Button>
        {applied !== "" && (
          <Button type="button" size="sm" icon={<X className="size-3.5" aria-hidden />} onClick={() => onApply("")}>
            Clear
          </Button>
        )}
      </div>
      <p id={`${list}-state`} aria-live="polite" className={state === null ? "sr-only" : state.ok ? "flex items-center gap-1 text-xs text-ok" : "text-xs text-danger"}>
        {state?.ok ? <Check className="size-3" aria-hidden /> : null}
        {state?.message ?? ""}
      </p>
    </form>
  );
}
