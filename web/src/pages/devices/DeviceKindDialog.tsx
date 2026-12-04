import { useEffect, useState } from "react";
import { api } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { Device, DeviceKind } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, InlineError } from "../../components/ui";

// A device's kind (ADR-0053): notification rules can be about servers or about workstations. What someone sets here wins
// over what the agent reports and over what the operating system's description says.

type Choice = "auto" | DeviceKind;

export const KIND_LABEL: Record<DeviceKind, string> = { server: "Server", workstation: "Workstation" };

/** How the page says a device's kind, or "" when nothing says. */
export function kindText(d: Pick<Device, "kind" | "kindSet">): string {
  if (!d.kind) return "";
  return d.kindSet ? KIND_LABEL[d.kind] : `${KIND_LABEL[d.kind]} (worked out)`;
}

/** Sets a device's kind, or hands it back to EasyRMM to work out. The server checks the right at the device's site. */
export function DeviceKindDialog({ device: d, open, onClose }: { device: Device; open: boolean; onClose: () => void }) {
  const toast = useToast();
  const [choice, setChoice] = useState<Choice>(d.kindSet && d.kind ? d.kind : "auto");
  const save = useApiMutation((c: Choice) => api.put<{ kind: DeviceKind | "" }>(`/devices/${d.id}/kind`, { kind: c === "auto" ? null : c }), {
    invalidate: [`/devices/${d.id}`, "/devices", "/device-tree", "/audit"],
    onSuccess: (_r, c) => {
      toast.success(c === "auto" ? `${d.name}'s kind is worked out again.` : `${d.name} is a ${KIND_LABEL[c].toLowerCase()}.`);
      onClose();
    },
  });
  useEffect(() => {
    if (open) {
      setChoice(d.kindSet && d.kind ? d.kind : "auto");
      save.reset();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);
  const options: { value: Choice; label: string; hint: string }[] = [
    { value: "auto", label: "Work it out", hint: "From what the agent reports, then the operating system's description." },
    { value: "server", label: "Server", hint: "Rules about servers match this device." },
    { value: "workstation", label: "Workstation", hint: "Rules about workstations match this device." },
  ];
  return (
    <Dialog
      open={open}
      onClose={onClose}
      title={`Kind of ${d.name}`}
      description="Notification rules can be about servers or about workstations. What you set here wins."
      footer={
        <>
          <Button onClick={onClose} disabled={save.isPending}>
            Cancel
          </Button>
          <Button variant="primary" loading={save.isPending} onClick={() => save.mutate(choice)}>
            Save
          </Button>
        </>
      }
    >
      <fieldset className="flex flex-col gap-2">
        <legend className="sr-only">Kind of device</legend>
        {options.map((o) => (
          <label key={o.value} className="flex items-start gap-2.5 text-sm">
            <input type="radio" name="device-kind" className="mt-0.5 size-4 accent-accent" checked={choice === o.value} onChange={() => setChoice(o.value)} />
            <span>
              <span className="font-medium">{o.label}</span>
              <span className="block text-muted">{o.hint}</span>
            </span>
          </label>
        ))}
      </fieldset>
      {save.error && <InlineError error={save.error} />}
    </Dialog>
  );
}
