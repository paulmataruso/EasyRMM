import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { pathKey } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, SelectField } from "../../../../../components/ui";
import { refusalText } from "../refusals";
import { usePeerHosts } from "../replica/useReplica";
import { useWinmodRead } from "../../winmod";
import { COPY_POLL_MS, COPY_STAGE_TEXT, copyGuardian, type CopyStage } from "./copy";
import { HOST_GUARDIANS, sameGuardian, shortThumb } from "./tpm";
import type { Guardian, HostGuardians } from "./types";

/**
 * Copy a guardian of this host to another host (ADR-0115 section 8.5): the fallback to the per-VM grant, for a VM that cannot be turned off and
 * for the nodes of a cluster. The other host can then open every TPM this guardian protects. Tier 3: this host's name, typed once, confirms the
 * three requests, and the server asks the step-up. Both hosts' guardian reads are kept fresh while the dialog is open: the server decides on them.
 */
export function CopyDialog({ device, guardian, onClose, pollMs = COPY_POLL_MS }: { device: Device; guardian: Guardian; onClose: () => void; pollMs?: number }) {
  const client = useQueryClient();
  const toast = useToast();
  const peers = usePeerHosts(device);
  const [peerId, setPeerId] = useState("");
  const [stage, setStage] = useState<CopyStage | null>(null);
  const peer = peers.find((p) => p.id === peerId);
  useWinmodRead<HostGuardians>(device.id, HOST_GUARDIANS, {}, true, 120);
  const dest = useWinmodRead<HostGuardians>(peerId, HOST_GUARDIANS, {}, peerId !== "", 120);
  const there = dest.data?.data ?? null;
  const has = there?.guardians.some((h) => h.encryptionKeyHere && sameGuardian(h, guardian)) === true;
  const noClient = there !== null && !there.available;
  const failure = dest.data?.failure ?? null;
  const ready = peer !== undefined && there !== null && !has && !noClient;
  const copy = useMutation<void, Error, Device>({
    mutationFn: (to) => copyGuardian(device, to, guardian, setStage, pollMs),
    onSuccess: () => {
      toast.success(`${peer?.name ?? "The other host"} has the guardian now and can open the TPMs it protects.`);
      onClose();
    },
    onSettled: () => {
      setStage(null);
      for (const id of [device.id, peerId]) {
        void client.invalidateQueries({ queryKey: pathKey(`/devices/${id}/hyperv/operations`) });
        void client.invalidateQueries({ queryKey: ["winmod", id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") });
      }
    },
  });
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Copy this host's guardian to another host"
      confirmLabel="Copy the guardian"
      tone="danger"
      // The dialog trims what is typed, so a text that ends in a space can never be typed: the button stays off until the form is ready.
      confirmText={ready ? device.name : `${device.name} `}
      loading={copy.isPending}
      error={copy.error}
      onConfirm={() => peer && copy.mutate(peer)}
    >
      <div className="flex flex-col gap-3">
        <p>
          The other host gets a copy of the guardian {guardian.name} with its private keys, so that it can open every virtual machine's TPM this guardian protects, now and later. Use
          this when a virtual machine cannot be turned off for Let another host open it, or for the nodes of a cluster.
        </p>
        <p className="text-sm text-muted">
          The other host makes a one-time key; this host sends the guardian encrypted to that key, and the other host adds it so that its keys cannot be copied again and deletes the
          one-time key. No key reaches the server or this console, and the copy is audited on both hosts.
        </p>
        <p className="text-sm text-muted">
          Guardian certificates: signing {shortThumb(guardian.signingThumbprint)}, encryption {shortThumb(guardian.encryptionThumbprint)}.
        </p>
        <SelectField label="The other host" value={peerId} onChange={(e) => setPeerId(e.target.value)} disabled={copy.isPending} hint="A Hyper-V host of this organization. Both hosts must be online now.">
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        {peerId !== "" && !there && !failure && <p className="text-sm text-muted">{dest.data?.lost ?? `Reading the guardians of ${peer?.name ?? "the other host"}…`}</p>}
        {failure && <Alert tone="danger">{refusalText(failure)}</Alert>}
        {noClient && <Alert tone="danger">{peer?.name} has no Host Guardian client, so it cannot hold a guardian.</Alert>}
        {has && <Alert tone="ok">{peer?.name} has this guardian already. Nothing needs to be done.</Alert>}
        {stage && <Alert tone="info">{COPY_STAGE_TEXT[stage]} Keep this window open.</Alert>}
        <p className="text-xs text-muted">
          To undo it, remove the guardian on the other host (its Overview, Guardians). That deletes the guardian and its keys there, and is refused while a virtual machine there names it.
        </p>
      </div>
    </ConfirmDialog>
  );
}
