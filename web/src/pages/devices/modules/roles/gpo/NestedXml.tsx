import { Button, TextField } from "../../../../../components/ui";

export interface XmlAttr { name: string; value: string }
/** An element inside an item's Properties (ADR-0083 amendment 40): a scheduled task's triggers, a TaskV2's Task Scheduler document, the Internet Settings' values. */
export interface Xml { name: string; attrs?: XmlAttr[]; text?: string; children?: Xml[] }

const NAME = /^[A-Za-z][A-Za-z0-9_]{0,60}$/;
const ATTR = /^[A-Za-z][A-Za-z0-9_]{0,40}$/;
export const MAX_NODES = 400;
export const MAX_DEPTH = 10;

const count = (xs: Xml[]): number => xs.reduce((n, x) => n + 1 + count(x.children ?? []), 0);

/** Why a nested tree would be refused (the server holds the same rules), or undefined. */
export function xmlError(xs: Xml[], depth = 1): string | undefined {
  if (depth === 1 && count(xs) > MAX_NODES) return `At most ${MAX_NODES} elements.`;
  if (depth > MAX_DEPTH) return `Elements are nested at most ${MAX_DEPTH} deep.`;
  for (const x of xs) {
    if (!NAME.test(x.name)) return `"${x.name}" is not an element name.`;
    if (/password/i.test(x.name)) return "EasyRMM does not write a password into a preference.";
    for (const a of x.attrs ?? []) {
      if (!ATTR.test(a.name)) return `"${a.name}" is not an attribute name.`;
      if (/password/i.test(a.name)) return "EasyRMM does not write a password into a preference.";
      if (a.value.length > 2048 || /[\r\n]/.test(a.value)) return `The value of ${a.name} is too long or has a line break.`;
    }
    if ((x.text ?? "").length > 4096) return `The text of ${x.name} is too long.`;
    if (x.text && (x.children ?? []).length > 0) return `${x.name} has text and elements; it can have only one.`;
    const e = xmlError(x.children ?? [], depth + 1);
    if (e) return e;
  }
  return undefined;
}

/** Starting points for the kinds that keep nested properties. */
export const NESTED_STARTS: Record<string, { label: string; tree: Xml[] }> = {
  Task: { label: "A daily trigger", tree: [{ name: "Triggers", children: [{ name: "Trigger", attrs: [{ name: "type", value: "DAILY" }, { name: "startHour", value: "2" }, { name: "startMinutes", value: "0" }, { name: "beginYear", value: "2026" }, { name: "beginMonth", value: "1" }, { name: "beginDay", value: "1" }, { name: "interval", value: "1" }] }] }] },
  TaskV2: {
    label: "A task that runs one program at start-up",
    tree: [{ name: "Task", attrs: [{ name: "version", value: "1.2" }], children: [
      { name: "Principals", children: [{ name: "Principal", attrs: [{ name: "id", value: "Author" }], children: [{ name: "UserId", text: "NT AUTHORITY\\System" }, { name: "LogonType", text: "S4U" }, { name: "RunLevel", text: "HighestAvailable" }] }] },
      { name: "Settings", children: [{ name: "Enabled", text: "true" }, { name: "ExecutionTimeLimit", text: "PT1H" }] },
      { name: "Triggers", children: [{ name: "BootTrigger", children: [{ name: "Enabled", text: "true" }] }] },
      { name: "Actions", attrs: [{ name: "Context", value: "Author" }], children: [{ name: "Exec", children: [{ name: "Command", text: "" }] }] },
    ] }],
  },
  ImmediateTaskV2: {
    label: "A task that runs one program once",
    tree: [{ name: "Task", attrs: [{ name: "version", value: "1.2" }], children: [
      { name: "Principals", children: [{ name: "Principal", attrs: [{ name: "id", value: "Author" }], children: [{ name: "UserId", text: "NT AUTHORITY\\System" }, { name: "LogonType", text: "S4U" }, { name: "RunLevel", text: "HighestAvailable" }] }] },
      { name: "Settings", children: [{ name: "Enabled", text: "true" }] },
      { name: "Actions", attrs: [{ name: "Context", value: "Author" }], children: [{ name: "Exec", children: [{ name: "Command", text: "" }] }] },
    ] }],
  },
};

function Rows({ attrs, onChange }: { attrs: XmlAttr[]; onChange: (a: XmlAttr[]) => void }) {
  return (
    <div className="flex flex-col gap-1">
      {attrs.map((a, i) => (
        <div key={i} className="grid grid-cols-[9rem_1fr_auto] gap-2">
          <TextField label={`Attribute name ${i + 1}`} className="[&>span]:sr-only" value={a.name} onChange={(e) => onChange(attrs.map((x, j) => (j === i ? { ...x, name: e.target.value } : x)))} />
          <TextField label={`Attribute value ${i + 1}`} className="[&>span]:sr-only" value={a.value} onChange={(e) => onChange(attrs.map((x, j) => (j === i ? { ...x, value: e.target.value } : x)))} />
          <Button size="sm" variant="ghost" onClick={() => onChange(attrs.filter((_, j) => j !== i))}>Remove</Button>
        </div>
      ))}
    </div>
  );
}

function Node({ x, onChange, onRemove }: { x: Xml; onChange: (x: Xml) => void; onRemove: () => void }) {
  const kids = x.children ?? [];
  return (
    <div className="rounded border border-line p-2">
      <div className="mb-1 flex flex-wrap items-center gap-2">
        <TextField label="Element" className="w-48 [&>span]:sr-only" value={x.name} onChange={(e) => onChange({ ...x, name: e.target.value })} />
        <Button size="sm" variant="ghost" onClick={() => onChange({ ...x, attrs: [...(x.attrs ?? []), { name: "", value: "" }] })}>Add attribute</Button>
        <Button size="sm" variant="ghost" onClick={() => onChange({ ...x, text: undefined, children: [...kids, { name: "" }] })}>Add element</Button>
        <Button size="sm" variant="danger-ghost" onClick={onRemove}>Remove element</Button>
      </div>
      <Rows attrs={x.attrs ?? []} onChange={(a) => onChange({ ...x, attrs: a })} />
      {kids.length === 0 ? (
        <TextField label={`Text of ${x.name || "the element"}`} className="mt-1 [&>span]:sr-only" placeholder="Text" value={x.text ?? ""} onChange={(e) => onChange({ ...x, text: e.target.value })} />
      ) : (
        <div className="ml-4 mt-2"><Tree xs={kids} onChange={(c) => onChange({ ...x, children: c })} /></div>
      )}
    </div>
  );
}

function Tree({ xs, onChange }: { xs: Xml[]; onChange: (x: Xml[]) => void }) {
  return (
    <div className="flex flex-col gap-2">
      {xs.map((x, i) => <Node key={i} x={x} onChange={(n) => onChange(xs.map((y, j) => (j === i ? n : y)))} onRemove={() => onChange(xs.filter((_, j) => j !== i))} />)}
    </div>
  );
}

/**
 * Editor of the elements inside an item's Properties. `kind` is the item's element (TaskV2, Task, ...) and offers a starting point where the
 * specification has a usual shape. The tree is sent as it is shown.
 */
export function NestedEditor({ kind, value, onChange }: { kind: string; value: Xml[]; onChange: (x: Xml[]) => void }) {
  const start = NESTED_STARTS[kind];
  return (
    <section aria-label="Nested properties">
      <h4 className="mb-1 text-sm font-semibold">Elements inside the properties</h4>
      <p className="mb-1 text-xs text-muted">Some kinds keep settings as elements: a task&apos;s triggers and actions, a TaskV2&apos;s whole task. They are shown and saved in order.</p>
      <Tree xs={value} onChange={onChange} />
      <div className="mt-2 flex gap-2">
        <Button size="sm" variant="ghost" onClick={() => onChange([...value, { name: "" }])}>Add an element…</Button>
        {start && value.length === 0 && <Button size="sm" variant="ghost" onClick={() => onChange(start.tree)}>Start with: {start.label}</Button>}
      </div>
    </section>
  );
}
