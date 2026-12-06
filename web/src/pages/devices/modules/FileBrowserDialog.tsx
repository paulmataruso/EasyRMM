import { useEffect, useMemo, useRef, useState, type KeyboardEvent } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { ChevronDown, ChevronRight, File, Folder, FolderOpen, HardDrive, Loader2, Monitor } from "lucide-react";
import type { Device } from "../../../api/types";
import { Dialog } from "../../../components/Dialog";
import { Button, cx, InlineError, Spinner } from "../../../components/ui";
import { formatSize } from "../../../lib/format";
import { failureText, runWinmod } from "./winmod";

/**
 * What a browse read answers (Hyper-V's host_browse and the shares module's folder_browse): with no path, the fixed disks
 * and the default folders; with a path, its sub-folders (and, for a file picker, its files).
 */
export interface BrowseData {
  path: string;
  parent: string;
  volumes: { path: string; label: string; freeBytes: number; sizeBytes: number }[];
  defaults: { label: string; path: string }[];
  items: { name: string; path: string; kind: "folder" | "file"; sizeBytes?: number }[];
  truncated: boolean;
}

type Item = BrowseData["items"][number];
type Listing = { state: "loading" } | { state: "error"; message: string } | { state: "done"; data: BrowseData };

/** One row of the tree. `key` is unique on screen (a default folder is also a child of its disk); `path` is what is read. */
interface Row {
  key: string;
  path: string;
  name: string;
  kind: "computer" | "drive" | "shortcut" | "folder";
  depth: number;
  parent: string | null;
  note?: string;
}

const ROOT = "computer";

/**
 * The one folder browser of the console, built like Windows' "Browse For Folder": the computer at the top, its disks under
 * it, and a tree of folders whose children are read from the computer when a node is opened. `action` is the read that
 * answers a {path} (or nothing, for the disks). In "folder" mode the tree picks a folder; in "file" mode the folders are
 * the tree and the files of the selected folder (those with one of `extensions`) are listed beside it.
 *
 * Keys: Up and Down move, Right opens or steps in, Left closes or steps out, Home and End jump, Enter picks.
 */
export function FileBrowserDialog({
  device,
  action,
  title,
  mode,
  extensions,
  refuse,
  onPick,
  onClose,
}: {
  device: Device;
  action: string;
  title: string;
  mode: "file" | "folder";
  /** Lower-case, with the dot: [".iso"]. Only for mode "file"; absent lists every file the read returns. */
  extensions?: string[];
  /** Why a folder cannot be picked (it can still be opened); null when it can. */
  refuse?: (path: string) => string | null;
  onPick: (path: string) => void;
  onClose: () => void;
}) {
  const client = useQueryClient();
  const [listings, setListings] = useState<Record<string, Listing>>({});
  const [open, setOpen] = useState<ReadonlySet<string>>(new Set([ROOT]));
  const [selected, setSelected] = useState(ROOT);
  const [file, setFile] = useState<string | null>(null);
  const tree = useRef<HTMLDivElement>(null);
  const requested = useRef(new Set<string>());

  // The listing of "" is the disks; any other path is a folder.
  function load(path: string, again = false) {
    if (requested.current.has(path) && !again) return;
    requested.current.add(path);
    setListings((l) => ({ ...l, [path]: { state: "loading" } }));
    client
      .fetchQuery({
        queryKey: ["browse", device.id, action, path],
        queryFn: () => runWinmod<BrowseData>(device.id, action, path ? { path } : {}),
        staleTime: 10_000,
        retry: false,
      })
      .then((out) => {
        const message = out.lost ?? (out.failure ? failureText(out.failure) : null);
        setListings((l) => ({ ...l, [path]: out.data ? { state: "done", data: out.data } : { state: "error", message: message ?? "The computer sent nothing." } }));
        if (!out.data) requested.current.delete(path);
      })
      .catch((e: unknown) => {
        requested.current.delete(path);
        setListings((l) => ({ ...l, [path]: { state: "error", message: e instanceof Error ? e.message : "The folder could not be read." } }));
      });
  }

  useEffect(() => {
    load("");
    // The dialog's own focus step runs after this one; the tree takes the keys once it has finished.
    const t = setTimeout(() => tree.current?.focus(), 0);
    return () => clearTimeout(t);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const rows = useMemo(() => {
    const out: Row[] = [{ key: ROOT, path: "", name: device.name, kind: "computer", depth: 0, parent: null }];
    const walk = (parentKey: string, path: string, depth: number) => {
      const l = listings[path];
      if (!l || l.state !== "done") return;
      const kids: Row[] = [];
      if (path === "") {
        for (const v of l.data.volumes) kids.push({ key: `d:${v.path}`, path: v.path, name: v.label ? `${v.label} (${v.path.replace(/\\$/, "")})` : v.path.replace(/\\$/, ""), kind: "drive", depth, parent: parentKey });
        for (const d of l.data.defaults) kids.push({ key: `s:${d.path}`, path: d.path, name: d.label, kind: "shortcut", depth, parent: parentKey, note: d.path });
      } else {
        for (const i of l.data.items) if (i.kind === "folder") kids.push({ key: `f:${i.path}`, path: i.path, name: i.name, kind: "folder", depth, parent: parentKey });
      }
      for (const k of kids) {
        out.push(k);
        if (open.has(k.key)) walk(k.key, k.path, depth + 1);
      }
    };
    walk(ROOT, "", 1);
    return out;
  }, [listings, open, device.name]);

  const index = Math.max(0, rows.findIndex((r) => r.key === selected));
  const current = rows[index]!;
  const listing = listings[current.kind === "computer" ? "" : current.path];
  const expandable = (r: Row) => {
    if (r.kind === "computer") return true;
    const l = listings[r.path];
    return !l || l.state !== "done" || l.data.items.some((i) => i.kind === "folder");
  };
  const refusal = current.kind === "computer" ? null : (refuse?.(current.path) ?? null);
  const wanted = (name: string) => !extensions || extensions.some((e) => name.toLowerCase().endsWith(e));
  const files: Item[] = mode === "file" && listing?.state === "done" && current.kind !== "computer" ? listing.data.items.filter((i) => i.kind === "file" && wanted(i.name)) : [];
  const chosen = mode === "file" ? file : current.kind === "computer" ? null : current.path;
  const canPick = chosen !== null && (mode === "file" || refusal === null);

  function select(r: Row) {
    setSelected(r.key);
    setFile(null);
    if (mode === "file" && r.kind !== "computer") load(r.path);
  }
  function toggle(r: Row, want?: boolean) {
    const isOpen = open.has(r.key);
    if (want === isOpen) return;
    setOpen((o) => {
      const n = new Set(o);
      if (isOpen) n.delete(r.key);
      else n.add(r.key);
      return n;
    });
    if (!isOpen) load(r.path, listings[r.path]?.state === "error");
  }
  function choose(r: Row) {
    if (mode === "folder" && r.kind !== "computer" && !(refuse?.(r.path) ?? null)) onPick(r.path);
    else toggle(r);
  }
  function key(e: KeyboardEvent) {
    const move = (i: number) => {
      const r = rows[Math.min(rows.length - 1, Math.max(0, i))]!;
      select(r);
      document.getElementById(rowId(r.key))?.scrollIntoView?.({ block: "nearest" });
    };
    switch (e.key) {
      case "ArrowDown": move(index + 1); break;
      case "ArrowUp": move(index - 1); break;
      case "Home": move(0); break;
      case "End": move(rows.length - 1); break;
      case "ArrowRight":
        if (!expandable(current)) break;
        if (!open.has(current.key)) toggle(current, true);
        else if (rows[index + 1]?.parent === current.key) move(index + 1);
        break;
      case "ArrowLeft":
        if (open.has(current.key) && current.kind !== "computer") toggle(current, false);
        else if (current.parent !== null) move(rows.findIndex((r) => r.key === current.parent));
        break;
      case "Enter":
        if (mode === "file" && file) onPick(file);
        else choose(current);
        break;
      default:
        return;
    }
    e.preventDefault();
    e.stopPropagation();
  }

  const root = listings[""];
  return (
    <Dialog
      open
      onClose={onClose}
      title={title}
      size={mode === "file" ? "lg" : "md"}
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={!canPick} onClick={() => chosen && onPick(chosen)}>
            OK
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-2">
        <div className={cx("grid gap-3", mode === "file" && "sm:grid-cols-2")}>
          <div
            ref={tree}
            role="tree"
            tabIndex={0}
            aria-label={`Folders of ${device.name}`}
            aria-activedescendant={rowId(current.key)}
            onKeyDown={key}
            className="h-72 overflow-auto rounded-md border border-line bg-surface p-1 text-sm focus-visible:outline-2 focus-visible:outline-accent"
          >
            {rows.map((r) => {
              const isOpen = open.has(r.key);
              const l = r.kind === "computer" ? root : listings[r.path];
              const loading = isOpen && l?.state === "loading";
              const isSel = r.key === selected;
              const Icon = r.kind === "computer" ? Monitor : r.kind === "drive" ? HardDrive : isOpen || isSel ? FolderOpen : Folder;
              return (
                <div
                  key={r.key}
                  id={rowId(r.key)}
                  role="treeitem"
                  aria-level={r.depth + 1}
                  aria-selected={isSel}
                  aria-expanded={expandable(r) ? isOpen : undefined}
                  onClick={() => select(r)}
                  onDoubleClick={() => toggle(r)}
                  style={{ paddingLeft: `${r.depth * 1.1 + 0.25}rem` }}
                  className={cx("flex cursor-default items-center gap-1 rounded py-0.5 pr-2", isSel ? "bg-accent-soft font-medium text-fg" : "text-muted hover:bg-hover hover:text-fg")}
                >
                  <span
                    aria-hidden
                    className="flex size-4 shrink-0 items-center justify-center"
                    onClick={(e) => {
                      e.stopPropagation();
                      if (expandable(r)) toggle(r);
                    }}
                  >
                    {loading ? <Loader2 className="size-3.5 animate-spin" /> : expandable(r) ? (isOpen ? <ChevronDown className="size-3.5" /> : <ChevronRight className="size-3.5" />) : null}
                  </span>
                  <Icon className={cx("size-4 shrink-0", r.kind === "folder" || r.kind === "shortcut" ? "text-warn" : "text-subtle")} aria-hidden />
                  <span className="truncate">{r.name}</span>
                  {r.note && <span className="truncate font-mono text-xs text-muted">{r.note}</span>}
                </div>
              );
            })}
            {root?.state === "loading" && <Spinner label="Reading the disks…" className="py-3" />}
          </div>
          {mode === "file" && (
            <ul className="flex h-72 flex-col gap-0.5 overflow-auto rounded-md border border-line p-1 text-sm" aria-label="Files in the folder">
              {files.length === 0 ? (
                <li className="p-2 text-muted">{current.kind === "computer" || listing?.state !== "done" ? "Pick a folder to see its files." : "This folder has no files of the kind that can be picked."}</li>
              ) : (
                files.map((f) => (
                  <li key={f.path}>
                    <Button
                      variant="ghost"
                      size="sm"
                      aria-pressed={file === f.path}
                      onClick={() => setFile(f.path)}
                      onDoubleClick={() => onPick(f.path)}
                      className={cx("w-full justify-start", file === f.path && "bg-accent-soft font-medium")}
                    >
                      <File className="size-4 shrink-0 text-subtle" aria-hidden />
                      <span className="truncate">{f.name}</span>
                      {f.sizeBytes !== undefined && <span className="ml-auto text-xs text-muted">{formatSize(f.sizeBytes)}</span>}
                    </Button>
                  </li>
                ))
              )}
            </ul>
          )}
        </div>
        <InlineError error={root?.state === "error" ? new Error(root.message) : listing?.state === "error" ? new Error(listing.message) : null} />
        {listing?.state === "done" && listing.data.truncated && <p className="text-xs text-muted">Only the first 500 entries of this folder are shown.</p>}
        <p className="flex items-baseline gap-2 text-sm">
          <span className="text-muted">{mode === "file" ? "File:" : "Folder:"}</span>
          <span className="min-w-0 flex-1 truncate font-mono text-xs" aria-label="Chosen path">{chosen ?? ""}</span>
        </p>
        {mode === "folder" && refusal && <p className="text-xs text-danger">{refusal}</p>}
      </div>
    </Dialog>
  );
}

/** An element id for a row: its key as hex, since a path holds spaces and other characters an id may not. */
const rowId = (key: string) => `fb-${Array.from(new TextEncoder().encode(key), (b) => b.toString(16).padStart(2, "0")).join("")}`;
