import { useState } from "react";
import { ArrowDown, ArrowUp } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { Alert, Badge, Button, Card, IconButton } from "../../../../../components/ui";
import { enumText } from "../core/vmText";
import type { VmDetail } from "../types";
import { CheckField, ChoiceField } from "./fields";
import { FormCard } from "./FormCard";
import { offReason } from "./liveRules";
import { ChangeDialog, useCanDestroy } from "./useSettings";

const TEMPLATES: readonly (readonly [string, string])[] = [
  ["MicrosoftWindows", "Microsoft Windows"],
  ["MicrosoftUEFICertificateAuthority", "Microsoft UEFI Certificate Authority (most Linux)"],
  ["OpenSourceShieldedVM", "Open Source Shielded VM"],
];

interface Draft {
  secureBoot: boolean;
  template: string;
  /** The positions of the current boot entries in the order wanted: [0, 1, 2] is the order now. */
  order: number[];
}

/** Secure Boot, the boot order, the virtual TPM and the configuration version: every one needs the VM off. */
export function FirmwareCard({ device, vm, blocked }: { device: Device; vm: VmDetail; blocked: string | null }) {
  const [edit, setEdit] = useState<Partial<Draft>>({});
  const f = vm.firmware;
  if (!f) {
    return (
      <Card title="Firmware and security">
        <Alert tone="warn">Hyper-V did not report this virtual machine's firmware.</Alert>
      </Card>
    );
  }
  const gen2 = vm.generation === 2;
  const identity = f.bootOrder.map((_, i) => i);
  const base: Draft = { secureBoot: f.secureBoot, template: f.template, order: identity };
  const d: Draft = { ...base, ...edit };
  const bootOff = offReason("firmware.bootOrder", vm);
  const move = (at: number, by: -1 | 1) =>
    setEdit((e) => {
      const next = [...(e.order ?? identity)];
      const to = at + by;
      if (to < 0 || to >= next.length) return e;
      [next[at], next[to]] = [next[to]!, next[at]!];
      return { ...e, order: next };
    });

  const changes: Record<string, unknown> = {};
  if (gen2 && d.secureBoot !== base.secureBoot) changes.secureBoot = d.secureBoot;
  if (gen2 && d.template !== base.template && d.template !== "") changes.template = d.template;
  if (d.order.join(",") !== identity.join(",")) changes.bootOrder = d.order.join(",");

  return (
    <FormCard
      device={device}
      vm={vm}
      title="Firmware and security"
      action="hyperv.vm_set_firmware"
      what="the firmware"
      changes={changes}
      blocked={blocked}
      onSaved={() => setEdit({})}
      after={<SecurityActions device={device} vm={vm} blocked={blocked} />}
    >
      {gen2 ? (
        <div className="grid gap-4 sm:grid-cols-2">
          <CheckField label="Secure Boot" field="firmware.secureBoot" vm={vm} checked={d.secureBoot} onChange={(v) => setEdit((e) => ({ ...e, secureBoot: v }))} blocked={blocked} />
          <ChoiceField
            label="Secure Boot template"
            field="firmware.template"
            vm={vm}
            value={d.template}
            onChange={(v) => setEdit((e) => ({ ...e, template: v }))}
            blocked={blocked}
            options={TEMPLATES.some(([v]) => v === d.template) ? TEMPLATES : [[d.template, d.template || "Not set"], ...TEMPLATES]}
          />
        </div>
      ) : (
        <p className="text-sm text-muted">This is a generation 1 virtual machine: it has no Secure Boot or virtual TPM.</p>
      )}
      <div className="flex flex-col gap-1">
        <span className="text-xs font-medium text-muted">Boot order, first to last</span>
        {d.order.length === 0 ? (
          <p className="text-sm text-muted">This virtual machine has nothing to boot from yet.</p>
        ) : (
          <ol className="flex flex-col gap-1">
            {d.order.map((pos, at) => (
              <li key={pos} className="flex items-center gap-2 rounded-md border border-line px-2 py-1 text-sm">
                <span className="w-5 text-muted">{at + 1}</span>
                <span className="flex-1">{enumText(f.bootOrder[pos] ?? "")}</span>
                <IconButton label="Move up" disabled={blocked !== null || bootOff !== null || at === 0} onClick={() => move(at, -1)}>
                  <ArrowUp className="size-4" aria-hidden />
                </IconButton>
                <IconButton label="Move down" disabled={blocked !== null || bootOff !== null || at === d.order.length - 1} onClick={() => move(at, 1)}>
                  <ArrowDown className="size-4" aria-hidden />
                </IconButton>
              </li>
            ))}
          </ol>
        )}
        {bootOff && <p className="text-xs text-muted">{bootOff}</p>}
      </div>
    </FormCard>
  );
}

/** The virtual TPM and the configuration version: their own dialogs, each with its own tier. */
function SecurityActions({ device, vm, blocked }: { device: Device; vm: VmDetail; blocked: string | null }) {
  const canDestroy = useCanDestroy(device);
  const [asking, setAsking] = useState<"tpm_on" | "tpm_off" | "upgrade" | null>(null);
  const off = offReason("security.tpm", vm);
  const gen2 = vm.generation === 2;
  const why = (needsDestroy: boolean) => blocked ?? off ?? (needsDestroy && !canDestroy ? "This needs the right to delete virtual machines." : undefined);
  return (
    <div className="mt-4 flex flex-col gap-2 border-t border-line pt-4">
      {gen2 && (
        <div className="flex flex-wrap items-center gap-3">
          <span className="text-sm">Virtual TPM</span>
          <Badge tone={vm.security.tpm ? "ok" : "neutral"}>{vm.security.tpm ? "On" : "Off"}</Badge>
          {vm.security.tpm ? (
            <Button size="sm" variant="danger-ghost" disabled={why(true) !== undefined} title={why(true)} onClick={() => setAsking("tpm_off")}>
              Turn off the TPM
            </Button>
          ) : (
            <Button size="sm" disabled={why(false) !== undefined} title={why(false)} onClick={() => setAsking("tpm_on")}>
              Turn on the TPM
            </Button>
          )}
        </div>
      )}
      <div className="flex flex-wrap items-center gap-3">
        <span className="text-sm">Configuration version</span>
        <Badge tone="neutral">{vm.version}</Badge>
        <Button size="sm" variant="danger-ghost" disabled={why(true) !== undefined} title={why(true)} onClick={() => setAsking("upgrade")}>
          Upgrade to the newest
        </Button>
      </div>
      {off && <p className="text-xs text-muted">{off}</p>}
      {asking === "tpm_on" && (
        <ChangeDialog device={device} vm={vm} action="hyperv.vm_tpm_enable" tier={2} title={`Turn on the TPM of ${vm.name}?`} confirmLabel="Turn on" onClose={() => setAsking(null)}>
          <p>The virtual machine gets a virtual TPM, protected by a key that is kept on this host. A virtual machine moved to another host cannot start until the key is moved with it.</p>
        </ChangeDialog>
      )}
      {asking === "tpm_off" && (
        <ChangeDialog device={device} vm={vm} action="hyperv.vm_tpm_disable" tier={3} tone="danger" title={`Turn off the TPM of ${vm.name}?`} confirmLabel="Turn off" onClose={() => setAsking(null)}>
          <p>The guest loses its virtual TPM. Anything it sealed to the TPM, such as a BitLocker key, can no longer be read: have the recovery key ready.</p>
        </ChangeDialog>
      )}
      {asking === "upgrade" && (
        <ChangeDialog device={device} vm={vm} action="hyperv.vm_upgrade_version" tier={3} tone="danger" title={`Upgrade the configuration version of ${vm.name}?`} confirmLabel="Upgrade" onClose={() => setAsking(null)}>
          <p>The virtual machine is moved to the newest configuration version this host supports. It cannot go back, and an older host cannot run it afterwards. A virtual machine with checkpoints is not upgraded.</p>
        </ChangeDialog>
      )}
    </div>
  );
}
