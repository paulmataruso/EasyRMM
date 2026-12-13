import { useEffect, useId, useMemo, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, Field, Input, KeyValueList, Segmented, SelectField, TextField } from "../../../../../components/ui";
import { useUrlState } from "../../../../../lib/urlState";
import { FileBrowserDialog } from "../../FileBrowserDialog";
import { runWinmod, useWinmodRead } from "../../winmod";
import { useSwitches } from "../network/switches";
import { refusalText } from "../refusals";
import type { HvStatus } from "../types";
import {
  DISK_MODES,
  SECURE_BOOT_TEMPLATES,
  buildRequest,
  initialState,
  problems,
  writesDisk,
  type CreateState,
  type DiskMode,
} from "./createModel";

const STEPS = ["Name and generation", "CPU and memory", "Disk", "Network and ISO", "Security, start and review"] as const;
const BROWSE = "hyperv.host_browse";

/** What a pick button opens: the folder or file browser of the host, in the mode the field needs. */
type Pick = { field: "folder" | "diskPath" | "parentPath" | "sourcePath" | "isoPath"; mode: "file" | "folder"; extensions?: string[]; title: string };

/** A whole number field: empty is "not a number", which the checks refuse with the field's own sentence. */
function NumberField({ label, value, onChange, error, hint, min, max, step = 1 }: { label: string; value: number; onChange: (n: number) => void; error?: string; hint?: ReactNode; min?: number; max?: number; step?: number }) {
  return (
    <TextField
      label={label}
      type="number"
      inputMode="numeric"
      min={min}
      max={max}
      step={step}
      value={Number.isNaN(value) ? "" : String(value)}
      onChange={(e) => onChange(e.target.value === "" ? Number.NaN : Number(e.target.value))}
      error={error}
      hint={hint}
    />
  );
}

/** A path field with a Browse button that opens the host's own folders. */
function PathField({ label, value, onChange, onBrowse, error, hint, placeholder }: { label: string; value: string; onChange: (v: string) => void; onBrowse: () => void; error?: string; hint?: ReactNode; placeholder?: string }) {
  const id = useId();
  return (
    <Field label={label} htmlFor={id} error={error} hint={hint}>
      <div className="flex gap-2">
        <Input id={id} className="min-w-0 flex-1" value={value} placeholder={placeholder} onChange={(e) => onChange(e.target.value)} aria-invalid={error ? true : undefined} />
        <Button onClick={onBrowse}>Browse…</Button>
      </div>
    </Field>
  );
}

const yesNo = (v: boolean) => (v ? "Yes" : "No");

/**
 * The New VM wizard (ADR-0099 section 4, WP-C): five short steps that send one request, `hyperv.vm_create`. The defaults make a working
 * machine, so the name alone is enough and Create is there from the first step. The host makes the machine step by step as an operation:
 * the wizard closes when the host has taken it and Tasks follows it, so nothing here waits on a disk being written.
 */
export function CreateWizard({ device, onClose }: { device: Device; onClose: () => void }) {
  const client = useQueryClient();
  const toast = useToast();
  const url = useUrlState();
  const status = useWinmodRead<HvStatus>(device.id, "hyperv.status", {});
  const switches = useSwitches(device);
  const hostFolder = status.data?.data?.host?.vmPath ?? "";
  const [s, setS] = useState<CreateState>(() => initialState(hostFolder));
  const [touchedFolder, setTouchedFolder] = useState(false);
  const [step, setStep] = useState(0);
  const [shown, setShown] = useState(false);
  const [pick, setPick] = useState<Pick | null>(null);
  // The idempotency key of this attempt: a new one after a refusal, so a corrected request is a new request (ADR-0099 section 1b.3).
  const [opId, setOpId] = useState(() => crypto.randomUUID());
  const set = (patch: Partial<CreateState>) => {
    setS((cur) => ({ ...cur, ...patch }));
  };
  // The host's own default folder fills the field once it is known, unless a person has already chosen one.
  useEffect(() => {
    if (hostFolder !== "" && !touchedFolder) setS((cur) => (cur.folder === "" ? { ...cur, folder: hostFolder } : cur));
  }, [hostFolder, touchedFolder]);

  const bad = useMemo(() => problems(s), [s]);
  const create = useMutation<unknown, Error, void>({
    mutationFn: async () => {
      const out = await runWinmod<unknown>(device.id, "hyperv.vm_create", buildRequest(s, opId));
      // "not found" here is a file the person named (the ISO, a parent or source disk): the script's own sentence says which.
      if (out.failure) throw new Error(out.failure.code === "not_found" && out.failure.message ? out.failure.message : refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onError: () => setOpId(crypto.randomUUID()),
    onSuccess: () => {
      toast.success(`${s.name} is being created. Follow it in Tasks.`);
      void client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") });
      url.set({ section: "tasks", vm: null, view: null });
      onClose();
    },
  });

  const err = (k: keyof CreateState) => (shown ? bad[k] : undefined);
  // The step a problem is on, so Create from any step takes a person to what must be put right.
  const stepOf: Record<keyof CreateState, number> = {
    name: 0, generation: 0, folder: 0, cpuCount: 1, memoryMB: 1, dynamic: 1, minMB: 1, maxMB: 1,
    diskMode: 2, diskType: 2, diskSizeGB: 2, diskPath: 2, parentPath: 2, sourcePath: 2,
    switchId: 3, vlanId: 3, isoPath: 3, secureBoot: 4, template: 4, tpm: 4, start: 4,
  };
  function submit() {
    setShown(true);
    const first = (Object.keys(bad) as (keyof CreateState)[]).map((k) => stepOf[k]).sort((a, b) => a - b)[0];
    if (first !== undefined) {
      setStep(first);
      return;
    }
    create.mutate();
  }
  // Next goes on when this step's own fields are right; what is wrong on it is shown.
  function next() {
    setShown(true);
    if (!(Object.keys(bad) as (keyof CreateState)[]).some((k) => stepOf[k] === step)) setStep(step + 1);
  }
  const last = step === STEPS.length - 1;

  const switchList = switches.data?.data?.switches ?? [];
  const chosenSwitch = switchList.find((w) => w.id === s.switchId);
  const slow = writesDisk(s);

  return (
    <>
      <Dialog
        open
        onClose={onClose}
        title="New virtual machine"
        description={`Step ${step + 1} of ${STEPS.length}: ${STEPS[step]}`}
        size="md"
        footer={
          <>
            {step > 0 && (
              <Button variant="ghost" onClick={() => setStep(step - 1)} disabled={create.isPending}>
                Back
              </Button>
            )}
            {!last && (
              <Button onClick={next} disabled={create.isPending}>
                Next
              </Button>
            )}
            <Button variant="primary" onClick={submit} loading={create.isPending}>
              Create
            </Button>
          </>
        }
      >
        <form
          className="flex flex-col gap-4"
          onSubmit={(e) => {
            e.preventDefault();
            submit();
          }}
        >
          {step === 0 && (
            <>
              <TextField label="Name" value={s.name} onChange={(e) => set({ name: e.target.value })} error={err("name")} autoFocus autoComplete="off" required />
              <Field label="Generation" hint={s.generation === 2 ? "Generation 2 starts from UEFI and suits current Windows and Linux." : "Generation 1 is for older systems that need BIOS and legacy devices."}>
                <Segmented
                  label="Generation"
                  value={String(s.generation) as "1" | "2"}
                  onChange={(v) => set({ generation: v === "1" ? 1 : 2, secureBoot: v === "2", tpm: false })}
                  options={[
                    { value: "2", label: "Generation 2" },
                    { value: "1", label: "Generation 1" },
                  ]}
                />
              </Field>
              <PathField
                label="Keep its files in"
                value={s.folder}
                onChange={(v) => (setTouchedFolder(true), set({ folder: v }))}
                onBrowse={() => setPick({ field: "folder", mode: "folder", title: "Choose the folder for the virtual machine" })}
                error={err("folder")}
                hint={hostFolder ? "The machine gets a folder of its own in here. This is the host's default." : "The machine gets a folder of its own in here."}
              />
            </>
          )}
          {step === 1 && (
            <>
              <NumberField label="Processors" value={s.cpuCount} onChange={(n) => set({ cpuCount: n })} error={err("cpuCount")} min={1} max={240} />
              <NumberField label="Memory (MB)" value={s.memoryMB} onChange={(n) => set({ memoryMB: n })} error={err("memoryMB")} min={32} step={2} hint="2048 MB is 2 GB." />
              <label className="flex items-start gap-2 text-sm">
                <input
                  type="checkbox"
                  className="mt-1"
                  checked={s.dynamic}
                  onChange={(e) => set({ dynamic: e.target.checked, minMB: Math.min(512, s.memoryMB), maxMB: Math.max(s.memoryMB * 4, s.memoryMB) })}
                />
                <span>
                  Use dynamic memory
                  <span className="block text-xs text-muted">The machine takes what it needs between a minimum and a maximum.</span>
                </span>
              </label>
              {s.dynamic && (
                <div className="grid grid-cols-2 gap-3">
                  <NumberField label="Minimum (MB)" value={s.minMB} onChange={(n) => set({ minMB: n })} error={err("minMB")} min={32} step={2} />
                  <NumberField label="Maximum (MB)" value={s.maxMB} onChange={(n) => set({ maxMB: n })} error={err("maxMB")} min={32} step={2} />
                </div>
              )}
            </>
          )}
          {step === 2 && (
            <>
              <SelectField label="Disk" value={s.diskMode} onChange={(e) => set({ diskMode: e.target.value as DiskMode })}>
                {DISK_MODES.map((m) => (
                  <option key={m.value} value={m.value}>
                    {m.label}
                  </option>
                ))}
              </SelectField>
              {s.diskMode === "new" && (
                <div className="grid grid-cols-2 gap-3">
                  <NumberField label="Size (GB)" value={s.diskSizeGB} onChange={(n) => set({ diskSizeGB: n })} error={err("diskSizeGB")} min={1} max={65536} />
                  <SelectField label="Type" value={s.diskType} onChange={(e) => set({ diskType: e.target.value === "fixed" ? "fixed" : "dynamic" })} hint={s.diskType === "dynamic" ? "Grows as the machine writes to it." : "Takes all of its size now."}>
                    <option value="dynamic">Dynamically expanding</option>
                    <option value="fixed">Fixed size</option>
                  </SelectField>
                </div>
              )}
              {s.diskMode === "existing" && (
                <PathField
                  label="Disk file"
                  value={s.diskPath}
                  onChange={(v) => set({ diskPath: v })}
                  onBrowse={() => setPick({ field: "diskPath", mode: "file", extensions: [".vhdx", ".vhd"], title: "Choose the disk" })}
                  error={err("diskPath")}
                  hint="A disk that no other machine uses."
                />
              )}
              {s.diskMode === "differencing" && (
                <PathField
                  label="Parent disk"
                  value={s.parentPath}
                  onChange={(v) => set({ parentPath: v })}
                  onBrowse={() => setPick({ field: "parentPath", mode: "file", extensions: [".vhdx", ".vhd"], title: "Choose the parent disk" })}
                  error={err("parentPath")}
                  hint="The new disk records only the changes. The parent is not changed, and no machine should have it attached."
                />
              )}
              {s.diskMode === "copy" && (
                <PathField
                  label="Disk to copy"
                  value={s.sourcePath}
                  onChange={(v) => set({ sourcePath: v })}
                  onBrowse={() => setPick({ field: "sourcePath", mode: "file", extensions: [".vhdx", ".vhd"], title: "Choose the disk to copy" })}
                  error={err("sourcePath")}
                  hint="The original is not changed."
                />
              )}
              {(s.diskMode === "new" || s.diskMode === "differencing" || s.diskMode === "copy") && (
                <PathField
                  label="Where to put the new disk"
                  value={s.diskPath}
                  onChange={(v) => set({ diskPath: v })}
                  onBrowse={() => setPick({ field: "diskPath", mode: "file", extensions: [".vhdx", ".vhd"], title: "Choose where the disk goes" })}
                  error={err("diskPath")}
                  placeholder="In the machine's folder"
                  hint="Leave empty to keep it in the machine's folder."
                />
              )}
              {slow && <Alert tone="info">A fixed or copied disk takes a while to write. The machine appears when it is ready: follow it in Tasks.</Alert>}
            </>
          )}
          {step === 3 && (
            <>
              <SelectField
                label="Network"
                value={s.switchId}
                onChange={(e) => set({ switchId: e.target.value })}
                hint={switches.data?.failure ? "The host's switches could not be read. The machine can be connected afterwards." : switchList.length === 0 && !switches.isPending ? "This host has no virtual switch yet." : undefined}
              >
                <option value="">Not connected</option>
                {switchList.map((w) => (
                  <option key={w.id} value={w.id}>
                    {w.name} ({w.type})
                  </option>
                ))}
              </SelectField>
              {chosenSwitch && <NumberField label="VLAN ID (0 for none)" value={s.vlanId} onChange={(n) => set({ vlanId: n })} error={err("vlanId")} min={0} max={4094} />}
              <PathField
                label="Installation ISO (optional)"
                value={s.isoPath}
                onChange={(v) => set({ isoPath: v })}
                onBrowse={() => setPick({ field: "isoPath", mode: "file", extensions: [".iso"], title: "Choose the ISO" })}
                error={err("isoPath")}
                hint="The machine starts from it when there is one."
              />
            </>
          )}
          {step === 4 && (
            <>
              {s.generation === 2 && (
                <>
                  <label className="flex items-start gap-2 text-sm">
                    <input type="checkbox" className="mt-1" checked={s.secureBoot} onChange={(e) => set({ secureBoot: e.target.checked })} />
                    <span>
                      Secure Boot
                      <span className="block text-xs text-muted">Only signed boot software starts.</span>
                    </span>
                  </label>
                  {s.secureBoot && (
                    <SelectField label="Secure Boot template" value={s.template} onChange={(e) => set({ template: e.target.value })} hint="Use the Linux one for most Linux distributions.">
                      {SECURE_BOOT_TEMPLATES.map((t) => (
                        <option key={t.value} value={t.value}>
                          {t.label}
                        </option>
                      ))}
                    </SelectField>
                  )}
                  <label className="flex items-start gap-2 text-sm">
                    <input type="checkbox" className="mt-1" checked={s.tpm} onChange={(e) => set({ tpm: e.target.checked })} />
                    <span>
                      Virtual TPM
                      <span className="block text-xs text-muted">Windows 11 needs it.</span>
                    </span>
                  </label>
                </>
              )}
              <label className="flex items-start gap-2 text-sm">
                <input type="checkbox" className="mt-1" checked={s.start} onChange={(e) => set({ start: e.target.checked })} />
                <span>Start it when it is made</span>
              </label>
              <KeyValueList
                narrow
                items={[
                  ["Name", s.name || "—"],
                  ["Generation", String(s.generation)],
                  ["Processors", Number.isNaN(s.cpuCount) ? "—" : String(s.cpuCount)],
                  ["Memory", s.dynamic ? `${s.memoryMB} MB, dynamic ${s.minMB} to ${s.maxMB} MB` : `${s.memoryMB} MB`],
                  ["Disk", DISK_MODES.find((m) => m.value === s.diskMode)?.label ?? ""],
                  ["Network", chosenSwitch ? `${chosenSwitch.name}${s.vlanId > 0 ? `, VLAN ${s.vlanId}` : ""}` : "Not connected"],
                  ["ISO", s.isoPath || "None"],
                  ...(s.generation === 2 ? ([["Secure Boot", yesNo(s.secureBoot)], ["Virtual TPM", yesNo(s.tpm)]] as [string, string][]) : []),
                  ["Start when made", yesNo(s.start)],
                ]}
              />
              {slow && <Alert tone="info">A fixed or copied disk takes a while to write. Follow it in Tasks.</Alert>}
            </>
          )}
          {create.error && <Alert tone="danger">{create.error.message}</Alert>}
        </form>
      </Dialog>
      {pick &&
        createPortal(
          <FileBrowserDialog
            device={device}
            action={BROWSE}
            title={pick.title}
            mode={pick.mode}
            extensions={pick.extensions}
            onPick={(path) => {
              if (pick.field === "folder") setTouchedFolder(true);
              set({ [pick.field]: path } as Partial<CreateState>);
              setPick(null);
            }}
            onClose={() => setPick(null)}
          />,
          document.body,
        )}
    </>
  );
}
