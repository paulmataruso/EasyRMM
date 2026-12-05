import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { File, Folder, HardDrive, CornerLeftUp } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { Button, EmptyState, InlineError, Spinner } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { runWinmod } from "../../winmod";
import { refusalText } from "../refusals";
import type { HvBrowse } from "../types";

/**
 * The host's own file browser (ADR-0099 section 9): the volumes and Hyper-V's default folders first, then one folder at
 * a time. It lists sub-folders and the files Hyper-V uses (.iso, .vhd, .vhdx, .avhdx, .vmcx), never anything under
 * Windows, Program Files or an EasyRMM folder. `mode` is what can be picked: a file of the extensions, or the folder.
 */
export function FileBrowserDialog({
  device,
  title,
  mode,
  extensions,
  onPick,
  onClose,
}: {
  device: Device;
  title: string;
  mode: "file" | "folder";
  /** Lower-case, with the dot: [".iso"]. Only for mode "file"; absent shows every file the browser lists. */
  extensions?: string[];
  onPick: (path: string) => void;
  onClose: () => void;
}) {
  const [path, setPath] = useState<string | null>(null);
  const read = useQuery({
    queryKey: ["hyperv-browse", device.id, path],
    queryFn: () => runWinmod<HvBrowse>(device.id, "hyperv.host_browse", path ? { path } : {}),
    retry: false,
    staleTime: 10_000,
  });
  const out = read.data;
  const data = out?.data ?? null;
  const failure = out?.failure ?? null;
  const shown = (data?.items ?? []).filter((i) => i.kind === "folder" || mode === "file");
  const wanted = (name: string) => !extensions || extensions.some((e) => name.toLowerCase().endsWith(e));
  return (
    <Dialog
      open
      onClose={onClose}
      title={title}
      size="lg"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          {mode === "folder" && (
            <Button variant="primary" disabled={!data || data.path === ""} onClick={() => data && onPick(data.path)}>
              Use this folder
            </Button>
          )}
        </>
      }
    >
      <div className="flex flex-col gap-2">
        <div className="flex items-center gap-2 text-sm">
          <span className="min-w-0 flex-1 truncate font-mono text-xs" aria-label="Folder">{data?.path || `Disks of ${device.name}`}</span>
          {data && data.path !== "" && (
            <Button size="sm" variant="ghost" icon={<CornerLeftUp className="size-3.5" aria-hidden />} onClick={() => setPath(data.parent || null)}>
              Up
            </Button>
          )}
        </div>
        {read.isPending && <Spinner label="Reading the folder…" />}
        <InlineError error={read.error ?? (out?.lost ? new Error(out.lost) : failure ? new Error(refusalText(failure)) : null)} />
        {data && data.path === "" && (
          <ul className="flex flex-col gap-1" aria-label="Disks and default folders">
            {data.defaults.map((d) => (
              <li key={d.path}>
                <Button variant="ghost" size="sm" className="w-full justify-start" onClick={() => setPath(d.path)}>
                  <Folder className="size-4 text-subtle" aria-hidden /> {d.label} <span className="truncate font-mono text-xs text-muted">{d.path}</span>
                </Button>
              </li>
            ))}
            {data.volumes.map((v) => (
              <li key={v.path}>
                <Button variant="ghost" size="sm" className="w-full justify-start" onClick={() => setPath(v.path)}>
                  <HardDrive className="size-4 text-subtle" aria-hidden /> {v.path} {v.label && <span>{v.label}</span>}
                  <span className="ml-auto text-xs text-muted">{formatSize(v.freeBytes)} free of {formatSize(v.sizeBytes)}</span>
                </Button>
              </li>
            ))}
          </ul>
        )}
        {data && data.path !== "" && (
          <>
            {shown.length === 0 ? (
              <EmptyState compact title="Nothing to pick here">{mode === "file" ? "This folder has no folders or disk and image files." : "This folder has no sub-folders. You can use it as it is."}</EmptyState>
            ) : (
              <ul className="flex max-h-80 flex-col gap-0.5 overflow-y-auto" aria-label="Folder contents">
                {shown.map((i) => {
                  const pickable = i.kind === "file" && wanted(i.name);
                  return (
                    <li key={i.path}>
                      <Button variant="ghost" size="sm"
                        disabled={i.kind === "file" && !pickable}
                        className="w-full justify-start"
                        onClick={() => (i.kind === "folder" ? setPath(i.path) : onPick(i.path))}
                      >
                        {i.kind === "folder" ? <Folder className="size-4 text-subtle" aria-hidden /> : <File className="size-4 text-subtle" aria-hidden />}
                        <span className="truncate">{i.name}</span>
                        {i.kind === "file" && <span className="ml-auto text-xs text-muted">{formatSize(i.sizeBytes)}</span>}
                      </Button>
                    </li>
                  );
                })}
              </ul>
            )}
            {data.truncated && <p className="text-xs text-muted">Only the first 500 entries are shown.</p>}
          </>
        )}
      </div>
    </Dialog>
  );
}
