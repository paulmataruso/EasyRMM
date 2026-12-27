import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Badge, Button, Card, InlineError } from "../../../../../components/ui";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
import { CopyDialog } from "./CopyDialog";
import { GUARDIAN_REMOVE } from "./copy";
import { grantedHost, HOST_GUARDIANS, shortThumb } from "./tpm";
import type { HostGuardian, HostGuardians } from "./types";

/** What a guardian is to this host, in words. */
function guardianKind(g: HostGuardian): string {
  const from = grantedHost(g.name);
  if (g.importedByEasyRMM && g.local) return `A copy of the guardian of ${from ?? "another host"}`;
  if (g.importedByEasyRMM) return `The public part of the guardian of ${from ?? "another host"}`;
  return g.local ? "This host's own guardian" : "The public part of another guardian";
}

/**
 * The guardians of a Hyper-V host (ADR-0115 sections 8.2 and 8.5): the certificates that open its virtual machines' TPMs. A host opens a TPM
 * when it holds the private keys of a guardian the key protector names. Copy to another host sends one of this host's own; Remove takes away
 * one EasyRMM added (a grant's public part or a copy), and the host refuses while a virtual machine names it.
 */
export function GuardiansCard({ device, offline }: { device: Device; offline: boolean }) {
  const { canAt } = useAuth();
  const trust = canAt("hyperv.trust", { organizationId: device.organizationId, siteId: device.siteId });
  const read = useWinmodRead<HostGuardians>(device.id, HOST_GUARDIANS, {});
  const [copying, setCopying] = useState<HostGuardian | null>(null);
  const [removing, setRemoving] = useState<HostGuardian | null>(null);
  const hg = read.data?.data ?? null;
  const failure = read.data?.failure ?? null;
  const off = offline || read.data?.offline === true;
  if (hg && !hg.available) return null;
  const blocked = off ? OFFLINE_REASON : !trust ? "This needs the right to manage trust between hosts." : undefined;
  return (
    <Card title="Guardians">
      <div className="flex flex-col gap-2">
        <p className="text-xs text-muted">
          The certificates that open the TPMs of virtual machines. This host can open a TPM when it holds the private keys of a guardian the key protector names.
        </p>
        {failure && <InlineError error={new Error(refusalText(failure))} />}
        {!hg && !failure && <p className="text-sm text-muted">{read.data?.lost ?? "Reading the guardians from the computer..."}</p>}
        {hg && (
          <ul className="flex flex-col divide-y divide-line">
            {hg.guardians.map((g) => (
              <li key={`${g.signingThumbprint}-${g.encryptionThumbprint}`} className="flex flex-wrap items-center justify-between gap-2 py-1.5 text-sm">
                <span>
                  <span className="font-medium">{g.name}</span>
                  <span className="block text-xs text-muted">
                    {guardianKind(g)}. Certificates {shortThumb(g.signingThumbprint)} and {shortThumb(g.encryptionThumbprint)}.
                  </span>
                </span>
                <span className="flex items-center gap-2">
                  {g.local ? <Badge tone="ok">Keys here</Badge> : <Badge tone="neutral">Public part</Badge>}
                  {g.local && !g.importedByEasyRMM && (
                    <Button size="sm" variant="ghost" disabled={blocked !== undefined || g.exportable !== true} title={blocked ?? (g.exportable === true ? undefined : "Its private keys cannot be exported, so it cannot be copied.")} onClick={() => setCopying(g)}>
                      Copy to another host...
                    </Button>
                  )}
                  {g.importedByEasyRMM && (
                    <Button size="sm" variant="ghost" disabled={blocked !== undefined} title={blocked} aria-label={`Remove the guardian ${g.name}`} onClick={() => setRemoving(g)}>
                      Remove...
                    </Button>
                  )}
                </span>
              </li>
            ))}
          </ul>
        )}
        {hg?.truncated && <p className="text-xs text-muted">The host has more guardians than are listed.</p>}
      </div>
      {copying && <CopyDialog device={device} guardian={copying} onClose={() => setCopying(null)} />}
      {removing && <RemoveDialog device={device} guardian={removing} onClose={() => setRemoving(null)} />}
    </Card>
  );
}

/** Removes a guardian EasyRMM added (tier 3: the host's name and a step-up). The host refuses while a virtual machine names it. */
function RemoveDialog({ device, guardian, onClose }: { device: Device; guardian: HostGuardian; onClose: () => void }) {
  const client = useQueryClient();
  const toast = useToast();
  const remove = useMutation<unknown, Error, void>({
    mutationFn: async () => {
      const params = { device: device.name, signingThumbprint: guardian.signingThumbprint.toUpperCase(), encryptionThumbprint: guardian.encryptionThumbprint.toUpperCase() };
      const out = await runWinmod<unknown>(device.id, GUARDIAN_REMOVE, params, confirmText(GUARDIAN_REMOVE, device.name));
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onSuccess: () => {
      toast.success(`The guardian ${guardian.name} was removed from ${device.name}.`);
      onClose();
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Remove the guardian ${guardian.name}?`}
      confirmLabel="Remove"
      tone="danger"
      confirmText={device.name}
      loading={remove.isPending}
      error={remove.error}
      onConfirm={() => remove.mutate()}
    >
      <p>
        {device.name} forgets this guardian and deletes its two certificates{guardian.local ? " and their private keys" : ""}. It can then no longer open a TPM through this guardian. The
        host refuses while a virtual machine here names it, so no TPM is lost.
      </p>
    </ConfirmDialog>
  );
}
