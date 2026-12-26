// The visual editor of one session wallpaper design (ADR-0142): the layers on the left, the screen in the middle, the
// selected layer's values on the right.

import { ArrowDown, ArrowUp, Image as ImageIcon, Redo2, Trash2, Type, Undo2 } from "lucide-react";
import { useEffect, useRef, useState, type ChangeEvent } from "react";
import { Link, useParams } from "react-router";
import { api, apiUrl, errorMessage } from "../../../api/client";
import { useApi, useApiMutation, useList } from "../../../api/hooks";
import type { Device } from "../../../api/types";
import type { Design, DesignView, Fit, ImageLayer, Layer, TextLayer, WallpaperOverview, WallpaperPreview } from "../../../api/wallpaperTypes";
import { useAuth } from "../../../auth/AuthContext";
import { Dialog } from "../../../components/Dialog";
import { useToast } from "../../../components/Toast";
import { Button, cx, ErrorState, Field, IconButton, InlineError, Input, PageHeader, Segmented, Select, SelectField, Spinner, Textarea } from "../../../components/ui";
import { CopyDialog, WALLPAPER } from "../WallpaperTab";
import { useHistory } from "./history";
import { ANCHORS, BUILTIN, FIELDS, layerName, newId } from "./layout";
import { Stage } from "./Stage";

const ASPECTS = [
  { value: "16:9", label: "16:9", ratio: 16 / 9 },
  { value: "16:10", label: "16:10", ratio: 16 / 10 },
  { value: "4:3", label: "4:3", ratio: 4 / 3 },
  { value: "21:9", label: "21:9", ratio: 21 / 9 },
];

const BACK = "/settings?tab=session-wallpaper";

export function DesignEditorPage() {
  const { id = "" } = useParams();
  const { can } = useAuth();
  const q = useApi<DesignView>(can("settings.manage") ? `${WALLPAPER}/designs/${encodeURIComponent(id)}` : null, undefined, { refetchOnWindowFocus: false });
  if (!can("settings.manage")) return <ErrorState error={new Error("You need permission to manage settings to open a design.")} />;
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  return <Editor key={q.data.id} design={q.data} />;
}

type Value = { name: string; document: Design };

function Editor({ design }: { design: DesignView }) {
  const id = design.id;
  const readOnly = id === BUILTIN;
  const toast = useToast();
  const history = useHistory<Value>({ name: design.name, document: design.document });
  const { value, change, undo, redo } = history;
  const doc = value.document;
  const [saved, setSaved] = useState(() => JSON.stringify(value));
  const dirty = !readOnly && JSON.stringify(value) !== saved;
  const [selected, setSelected] = useState<string | null>(null);
  const [aspect, setAspect] = useState("16:9");
  const [previewing, setPreviewing] = useState(false);
  const [copying, setCopying] = useState(false);
  // Which design is the default decides whether editing the built-in offers to replace it.
  const overview = useApi<WallpaperOverview>(readOnly ? WALLPAPER : null);
  const ratio = ASPECTS.find((a) => a.value === aspect)?.ratio ?? 16 / 9;
  const layer = doc.layers.find((l) => l.id === selected) ?? null;
  const assetUrl = (sha: string) => apiUrl(`${WALLPAPER}/designs/${id}/assets/${sha}`);

  const save = useApiMutation((v: Value) => api.put(`${WALLPAPER}/designs/${id}`, v), {
    invalidate: [WALLPAPER, "/audit"],
    onSuccess: (_, v) => {
      setSaved(JSON.stringify(v));
      toast.success("Design saved. Computers draw it from their next session.");
    },
  });

  const edit = (next: (d: Design) => Design, key: string | null = null) => change((v) => ({ ...v, document: next(v.document) }), key);
  const patch = (layerId: string, values: Partial<ImageLayer> | Partial<TextLayer>, key: string | null) =>
    edit((d) => ({ ...d, layers: d.layers.map((l) => (l.id === layerId ? ({ ...l, ...values } as Layer) : l)) }), key);
  const add = (l: Layer) => {
    edit((d) => ({ ...d, layers: [...d.layers, l] }));
    setSelected(l.id);
  };
  const removeLayer = (layerId: string) => {
    edit((d) => ({ ...d, layers: d.layers.filter((l) => l.id !== layerId) }));
    setSelected(null);
  };
  const reorder = (layerId: string, by: number) =>
    edit((d) => {
      const from = d.layers.findIndex((l) => l.id === layerId);
      const to = from + by;
      const layers = [...d.layers];
      const [moved] = layers.splice(from, 1);
      if (!moved || to < 0 || to > d.layers.length - 1) return d;
      layers.splice(to, 0, moved);
      return { ...d, layers };
    });

  const upload = useApiMutation((file: File) => api.upload<{ sha256: string }>(`${WALLPAPER}/designs/${id}/assets`, file), { invalidate: ["/audit"] });
  const pick = (use: (sha: string) => void) => (file: File) => upload.mutate(file, { onSuccess: (a) => use(a.sha256), onError: (e) => toast.error(errorMessage(e)) });

  useEffect(() => {
    const keys = (e: globalThis.KeyboardEvent) => {
      // A text box undoes its own typing.
      if (!(e.ctrlKey || e.metaKey) || (e.target instanceof Element && e.target.matches("input, textarea"))) return;
      const k = e.key.toLowerCase();
      if (k === "z" && !e.shiftKey) undo();
      else if (k === "y" || (k === "z" && e.shiftKey)) redo();
      else return;
      e.preventDefault();
    };
    window.addEventListener("keydown", keys);
    return () => window.removeEventListener("keydown", keys);
  }, [undo, redo]);

  useEffect(() => {
    if (!dirty) return;
    const warn = (e: BeforeUnloadEvent) => e.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [dirty]);

  return (
    <>
      <PageHeader
        breadcrumb={
          <>
            <Link to="/settings">Settings</Link> / <Link to={BACK}>Session wallpaper</Link>
          </>
        }
        title={value.name || "Design"}
        subtitle={readOnly ? "The built-in picture. It always stays as it is: Edit makes your own copy to change." : dirty ? "Changes not saved yet." : "Saved."}
        actions={
          readOnly ? (
            <Button variant="primary" onClick={() => setCopying(true)}>
              Edit
            </Button>
          ) : (
            <>
              <IconButton label="Undo" onClick={undo} disabled={!history.canUndo}>
                <Undo2 className="size-4" aria-hidden />
              </IconButton>
              <IconButton label="Redo" onClick={redo} disabled={!history.canRedo}>
                <Redo2 className="size-4" aria-hidden />
              </IconButton>
              <Button onClick={() => setPreviewing(true)}>Preview on a device</Button>
              <Button variant="primary" onClick={() => save.mutate(value)} loading={save.isPending} disabled={!dirty}>
                Save
              </Button>
            </>
          )
        }
      />
      <InlineError error={save.error} />
      <div className="flex flex-col gap-4 xl:flex-row xl:items-start">
        <aside className="flex w-full shrink-0 flex-col gap-2 xl:w-56" aria-label="Layers">
          {!readOnly && (
            <>
              <Button
                icon={<Type className="size-4" aria-hidden />}
                onClick={() => add({ id: newId(doc), type: "text", anchor: "bottom-left", x: 2, y: 3, text: "{device.name}", font: "sans", size: 2.5, maxWidth: 40, color: "#ffffff", align: "left", lineSpacing: 1.25, shadow: true })}
              >
                Add text
              </Button>
              <FileButton
                label="Add picture"
                icon={<ImageIcon className="size-4" aria-hidden />}
                busy={upload.isPending}
                onFile={pick((image) => add({ id: newId(doc), type: "image", anchor: "top-left", x: 2, y: 3, image, width: 15, opacity: 1 }))}
              />
            </>
          )}
          <ul className="divide-y divide-line rounded-lg border border-line bg-surface">
            {[...doc.layers].reverse().map((l) => (
              <li key={l.id} className={cx("flex items-center gap-1 px-1", selected === l.id && "bg-accent-soft")}>
                <button type="button" className="min-w-0 flex-1 truncate px-2 py-2 text-left text-sm" aria-current={selected === l.id} onClick={() => setSelected(l.id)}>
                  {layerName(l)}
                </button>
                {!readOnly && selected === l.id && (
                  <>
                    <IconButton label="Bring forward" onClick={() => reorder(l.id, 1)}>
                      <ArrowUp className="size-4" aria-hidden />
                    </IconButton>
                    <IconButton label="Send back" onClick={() => reorder(l.id, -1)}>
                      <ArrowDown className="size-4" aria-hidden />
                    </IconButton>
                    <IconButton label="Delete layer" onClick={() => removeLayer(l.id)}>
                      <Trash2 className="size-4" aria-hidden />
                    </IconButton>
                  </>
                )}
              </li>
            ))}
            <li className={cx(selected === null && "bg-accent-soft")}>
              <button type="button" className="w-full px-3 py-2 text-left text-sm" aria-current={selected === null} onClick={() => setSelected(null)}>
                Background
              </button>
            </li>
          </ul>
        </aside>
        <div className="min-w-0 flex-1">
          <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
            <Segmented label="Screen shape" options={ASPECTS} value={aspect} onChange={setAspect} />
            <span className="text-xs text-muted">Sample data. Drag to move; arrow keys nudge; Delete removes.</span>
          </div>
          <Stage design={doc} aspect={ratio} assetUrl={assetUrl} selected={selected} readOnly={readOnly} onSelect={setSelected} onChange={patch} onSettle={history.settle} onRemove={removeLayer} />
        </div>
        <aside className="w-full shrink-0 rounded-lg border border-line bg-surface p-3 xl:w-72" aria-label="Properties">
          <fieldset disabled={readOnly} className="space-y-3">
            {!readOnly && (
              <Field label="Design name" htmlFor="design-name">
                <Input id="design-name" value={value.name} maxLength={100} onChange={(e) => change((v) => ({ ...v, name: e.target.value }), "name")} />
              </Field>
            )}
            {layer === null ? (
              <BackgroundFields design={doc} edit={edit} busy={upload.isPending} pick={pick} />
            ) : (
              <>
                {layer.type === "text" ? (
                  <TextFields key={layer.id} layer={layer} patch={(v, key) => patch(layer.id, v, key && `${layer.id}.${key}`)} />
                ) : (
                  <>
                    <NumberField label="Width (% of screen)" value={layer.width} min={1} max={100} step={0.5} onChange={(width) => patch(layer.id, { width }, `${layer.id}.width`)} />
                    <NumberField label="Opacity (0 to 1)" value={layer.opacity} min={0} max={1} step={0.05} onChange={(opacity) => patch(layer.id, { opacity }, `${layer.id}.opacity`)} />
                    <FileButton label="Replace picture" busy={upload.isPending} onFile={pick((image) => patch(layer.id, { image }, null))} />
                  </>
                )}
                <SelectField label="Anchored to" value={layer.anchor} onChange={(e) => patch(layer.id, { anchor: e.target.value as Layer["anchor"], x: 2, y: 3 }, null)}>
                  {ANCHORS.map((a) => (
                    <option key={a.id} value={a.id}>
                      {a.label}
                    </option>
                  ))}
                </SelectField>
                <div className="grid grid-cols-2 gap-2">
                  <NumberField label="Offset across (%)" value={layer.x} min={-100} max={100} step={0.5} onChange={(x) => patch(layer.id, { x }, `${layer.id}.x`)} />
                  <NumberField label="Offset down (%)" value={layer.y} min={-100} max={100} step={0.5} onChange={(y) => patch(layer.id, { y }, `${layer.id}.y`)} />
                </div>
              </>
            )}
          </fieldset>
        </aside>
      </div>
      {previewing && <DevicePreview id={id} design={doc} ratio={ratio} onClose={() => setPreviewing(false)} />}
      {copying && <CopyDialog source={{ id, name: design.name }} edit useByDefault={overview.data?.default === BUILTIN} onClose={() => setCopying(false)} />}
    </>
  );
}

function FileButton({ label, icon, busy, onFile }: { label: string; icon?: React.ReactNode; busy: boolean; onFile: (f: File) => void }) {
  const input = useRef<HTMLInputElement>(null);
  const chosen = (e: ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    e.target.value = "";
    if (file) onFile(file);
  };
  return (
    <>
      <Button icon={icon} loading={busy} onClick={() => input.current?.click()}>
        {label}
      </Button>
      <input ref={input} type="file" accept="image/png,image/jpeg" className="hidden" aria-label={`${label} file`} onChange={chosen} />
    </>
  );
}

function NumberField({ label, value, min, max, step, onChange }: { label: string; value: number; min: number; max: number; step: number; onChange: (v: number) => void }) {
  // What is typed is kept as typed; the design takes it when it is a number in range.
  const [typed, setTyped] = useState<{ for: number; text: string } | null>(null);
  const text = typed && typed.for === value ? typed.text : String(value);
  return (
    <label className="block text-sm font-medium">
      {label}
      <Input
        type="number"
        className="mt-1"
        value={text}
        min={min}
        max={max}
        step={step}
        onChange={(e) => {
          const n = Number(e.target.value);
          const good = e.target.value !== "" && n >= min && n <= max;
          setTyped({ for: good ? n : value, text: e.target.value });
          if (good) onChange(n);
        }}
        onBlur={() => setTyped(null)}
      />
    </label>
  );
}

function ColorField({ label, value, onChange }: { label: string; value: string; onChange: (v: string) => void }) {
  return (
    <label className="flex items-center justify-between gap-2 text-sm font-medium">
      {label}
      <input type="color" className="h-8 w-12 rounded border border-line bg-surface" value={value} onChange={(e) => onChange(e.target.value)} />
    </label>
  );
}

function Check({ label, checked, onChange }: { label: string; checked: boolean; onChange: (v: boolean) => void }) {
  return (
    <label className="flex items-center gap-2 text-sm">
      <input type="checkbox" className="size-4 accent-accent" checked={checked} onChange={(e) => onChange(e.target.checked)} />
      {label}
    </label>
  );
}

function BackgroundFields({ design, edit, busy, pick }: {
  design: Design;
  edit: (next: (d: Design) => Design, key?: string | null) => void;
  busy: boolean;
  pick: (use: (sha: string) => void) => (file: File) => void;
}) {
  const bg = design.background;
  const set = (values: Partial<Design["background"]>, key: string | null) => edit((d) => ({ ...d, background: { ...d.background, ...values } }), key);
  return (
    <>
      <h2 className="text-sm font-semibold">Background</h2>
      <ColorField label="Color" value={bg.color} onChange={(color) => set({ color }, "bg.color")} />
      <div className="flex flex-wrap gap-2">
        <FileButton label={bg.image ? "Replace wallpaper" : "Add wallpaper"} busy={busy} onFile={pick((image) => set({ image, fit: bg.fit ?? "fill" }, null))} />
        {bg.image && (
          <Button variant="ghost" onClick={() => set({ image: undefined, fit: undefined }, null)}>
            Remove wallpaper
          </Button>
        )}
      </div>
      {bg.image && (
        <SelectField label="Fit" value={bg.fit} onChange={(e) => set({ fit: e.target.value as Fit }, null)}>
          <option value="fill">Fill the screen (crops)</option>
          <option value="fit">Fit inside the screen</option>
          <option value="stretch">Stretch</option>
          <option value="center">Center</option>
          <option value="tile">Tile</option>
        </SelectField>
      )}
      <Check label="Darken or lighten behind the text" checked={bg.overlay !== undefined} onChange={(on) => set({ overlay: on ? { color: "#000000", opacity: 0.35 } : undefined }, null)} />
      {bg.overlay && (
        <>
          <ColorField label="Overlay color" value={bg.overlay.color} onChange={(color) => set({ overlay: { ...bg.overlay!, color } }, "bg.overlay.color")} />
          <NumberField label="Overlay opacity (0 to 1)" value={bg.overlay.opacity} min={0} max={1} step={0.05} onChange={(opacity) => set({ overlay: { ...bg.overlay!, opacity } }, "bg.overlay.opacity")} />
        </>
      )}
    </>
  );
}

function TextFields({ layer, patch }: { layer: TextLayer; patch: (v: Partial<TextLayer>, key: string | null) => void }) {
  const box = useRef<HTMLTextAreaElement>(null);
  const insert = (what: string) => {
    const at = box.current?.selectionStart ?? layer.text.length;
    const to = box.current?.selectionEnd ?? at;
    patch({ text: layer.text.slice(0, at) + what + layer.text.slice(to) }, null);
  };
  return (
    <>
      <Field label="Text" htmlFor="layer-text" hint="A line whose fields are all empty on a computer is left out.">
        <Textarea id="layer-text" ref={box} rows={6} maxLength={2000} value={layer.text} onChange={(e) => patch({ text: e.target.value }, "text")} />
      </Field>
      <Select aria-label="Insert a field" value="" onChange={(e) => e.target.value && insert(e.target.value === "tab" ? "\t" : `{${e.target.value}}`)}>
        <option value="">Insert a field…</option>
        {FIELDS.map((f) => (
          <option key={f.name} value={f.name}>
            {f.label}
          </option>
        ))}
        <option value="tab">Second column (tab)</option>
      </Select>
      <SelectField label="Font" value={layer.font} onChange={(e) => patch({ font: e.target.value as TextLayer["font"] }, null)}>
        <option value="sans">Sans</option>
        <option value="sans-bold">Sans bold</option>
        <option value="mono">Mono</option>
      </SelectField>
      <div className="grid grid-cols-2 gap-2">
        <NumberField label="Size (% of height)" value={layer.size} min={0.5} max={20} step={0.1} onChange={(size) => patch({ size }, "size")} />
        <NumberField label="Line spacing" value={layer.lineSpacing} min={0.8} max={3} step={0.05} onChange={(lineSpacing) => patch({ lineSpacing }, "spacing")} />
      </div>
      <NumberField label="Wrap at (% of width)" value={layer.maxWidth} min={5} max={100} step={1} onChange={(maxWidth) => patch({ maxWidth }, "maxWidth")} />
      <ColorField label="Color" value={layer.color} onChange={(color) => patch({ color }, "color")} />
      {layer.text.includes("\t") && <ColorField label="First column color" value={layer.labelColor ?? layer.color} onChange={(labelColor) => patch({ labelColor }, "labelColor")} />}
      <Segmented
        label="Alignment"
        options={[
          { value: "left", label: "Left" },
          { value: "center", label: "Center" },
          { value: "right", label: "Right" },
        ]}
        value={layer.align}
        onChange={(align) => patch({ align }, null)}
      />
      <Check label="Shadow" checked={layer.shadow ?? false} onChange={(shadow) => patch({ shadow }, null)} />
      <Check label="Outline" checked={layer.outline ?? false} onChange={(outline) => patch({ outline }, null)} />
      <Check label="Panel behind the text" checked={layer.panel !== undefined} onChange={(on) => patch({ panel: on ? { color: "#000000", opacity: 0.6 } : undefined }, null)} />
      {layer.panel && (
        <>
          <ColorField label="Panel color" value={layer.panel.color} onChange={(color) => patch({ panel: { ...layer.panel!, color } }, "panel.color")} />
          <NumberField label="Panel opacity (0 to 1)" value={layer.panel.opacity} min={0} max={1} step={0.05} onChange={(opacity) => patch({ panel: { ...layer.panel!, opacity } }, "panel.opacity")} />
        </>
      )}
    </>
  );
}

/** The picture the server draws, with the agent's renderer, from one device's facts. */
function DevicePreview({ id, design, ratio, onClose }: { id: string; design: Design; ratio: number; onClose: () => void }) {
  const devices = useList<Device>("/devices");
  const [device, setDevice] = useState("");
  const draw = useApiMutation((deviceId: string) =>
    api.post<WallpaperPreview>(`${WALLPAPER}/designs/${id}/preview`, { document: design, width: 1280, height: Math.round(1280 / ratio), deviceId }),
  );
  const missing = draw.data?.missing.map((m) => FIELDS.find((f) => f.name === m)?.label ?? m) ?? [];
  return (
    <Dialog open onClose={onClose} title="Preview on a device" size="lg" description="Drawn exactly as the computer draws it, from what the server knows of it.">
      <div className="space-y-3">
        <SelectField
          label="Device"
          value={device}
          onChange={(e) => {
            setDevice(e.target.value);
            if (e.target.value) draw.mutate(e.target.value);
          }}
        >
          <option value="">Choose a device…</option>
          {devices.items.map((d) => (
            <option key={d.id} value={d.id}>
              {d.name} ({d.organizationName})
            </option>
          ))}
        </SelectField>
        {draw.isPending && <Spinner label="Drawing…" />}
        <InlineError error={draw.error} />
        {draw.data && (
          <>
            <img src={`data:image/png;base64,${draw.data.png}`} alt="The wallpaper as this device draws it" className="w-full rounded-md border border-line" />
            {missing.length > 0 && <p className="text-xs text-muted">Not known to the server, so empty here: {missing.join(", ")}. The computer fills in what it can read itself.</p>}
          </>
        )}
      </div>
    </Dialog>
  );
}
