import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Button, Field, Input } from "../../../../../components/ui";
import { formatSize } from "../../../../../lib/format";
import { FileBrowserDialog } from "../../FileBrowserDialog";
import { useFreeBytes } from "./useTransfer";

/** A host folder: typed or picked with the host's own folder browser, with the free space of its disk under it. */
export function FolderField({ device, label, value, onChange, neededMb, onPicked }: { device: Device; label: string; value: string; onChange: (v: string) => void; neededMb: number; onPicked?: (v: string) => void }) {
  const [browse, setBrowse] = useState(false);
  const free = useFreeBytes(device, value);
  const needed = neededMb * 2 ** 20;
  return (
    <Field
      label={label}
      hint={
        free === null ? undefined : needed > 0 ? `${formatSize(free)} free on this disk; this needs about ${formatSize(needed)}, and EasyRMM keeps a reserve.` : `${formatSize(free)} free on this disk.`
      }
    >
      <div className="flex gap-2">
        <Input aria-label={label} value={value} onChange={(e) => onChange(e.target.value)} placeholder="D:\\Exports" className="min-w-0 flex-1 font-mono" />
        <Button onClick={() => setBrowse(true)}>Browse…</Button>
      </div>
      {browse && (
        <FileBrowserDialog
          device={device}
          action="hyperv.host_browse"
          title={label}
          mode="folder"
          onPick={(p) => {
            onChange(p);
            onPicked?.(p);
            setBrowse(false);
          }}
          onClose={() => setBrowse(false)}
        />
      )}
    </Field>
  );
}
