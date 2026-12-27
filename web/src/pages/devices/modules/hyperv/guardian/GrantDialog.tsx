import { useRef, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, SelectField } from "../../../../../components/ui";
import { refusalText } from "../refusals";
import { usePeerHosts } from "../replica/useReplica";
import type { VmDetail } from "../types";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
import { canOpen, GUARDIAN_EXPORT, HOST_GUARDIANS, shortThumb, TPM_GRANT } from "./tpm";
import type { HostGuardians, PublicGuardian, TpmStatus } from "./types";

/**
 * The per-VM grant (ADR-0115 section 8.4): another host may open this VM's TPM. No private key moves: the server reads the other host's public
 * guardian on it (the two reads below, kept fresh while the dialog is open), and this host adds it to the key protector. Hyper-V changes a key
 * protector only while the virtual machine is off. Tier 3: the typed name and a step-up. When it cannot be turned off, onCopy (when given) offers
 * the guardian copy instead.
 */
export function GrantDialog({ device, vm, status, onClose, onCopy }: { device: Device; vm: VmDetail; status: TpmStatus; onClose: () => void; onCopy?: () => void }) {
  const peers = usePeerHosts(device);
  const [peerId, setPeerId] = useState("");
  const [startVm, setStartVm] = useState(true);
  const peer = peers.find((p) => p.id === peerId);
  const warm = peerId !== "";
  const guardians = useWinmodRead<HostGuardians>(peerId, HOST_GUARDIANS, {}, warm, 120);
  const exported = useWinmodRead<PublicGuardian>(peerId, GUARDIAN_EXPORT, {}, warm, 120);
  const run = useGrant(device);
  const toast = useToast();
  const off = vm.state === "off";
  const already = guardians.data?.data ? canOpen(status, guardians.data.data) === true : false;
  const failure = exported.data?.failure ?? guardians.data?.failure ?? null;
  const lost = exported.data?.lost ?? guardians.data?.lost ?? null;
  const pub = exported.data?.data ?? null;
  const ready = off && peer !== undefined && pub !== null && !already;
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Let another host open the TPM of ${vm.name}`}
      confirmLabel="Let it open the TPM"
      tone="danger"
      // The dialog trims what is typed, so a text that ends in a space can never be typed: the button stays off until the form is ready.
      confirmText={ready ? vm.name : `${vm.name} `}
      loading={run.isPending}
      error={run.error}
      onConfirm={() =>
        run.mutate(
          { vm, peerDeviceId: peerId, startVm },
          {
            onSuccess: () => {
              toast.success(`Letting ${peer?.name ?? "the other host"} open the TPM of ${vm.name}. Follow it in Tasks.`);
              onClose();
            },
          },
        )
      }
    >
      <div className="flex flex-col gap-3">
        <p>
          The other host's guardian (its public part: two certificates) is added to this virtual machine's key protector, so that its copy can start there after a move or a failover. No
          private key leaves either host, and this host can still open the TPM.
        </p>
        {!off && (
          <Alert tone="warn">
            Turn the virtual machine off first (not saved or paused): Hyper-V changes a key protector only while the virtual machine is off.
            {onCopy && (
              <>
                {" "}If it cannot be turned off, copy this host&apos;s guardian to the other host instead: it can then open every TPM this host&apos;s guardian protects.
                <span className="mt-2 block">
                  <Button size="sm" variant="ghost" onClick={onCopy}>
                    Copy this host&apos;s guardian...
                  </Button>
                </span>
              </>
            )}
          </Alert>
        )}
        <SelectField label="The other host" value={peerId} onChange={(e) => setPeerId(e.target.value)} hint="A Hyper-V host of this organization. It must be online now, so that its guardian can be read.">
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        {warm && !pub && !failure && <p className="text-sm text-muted">{lost ?? `Reading the guardian of ${peer?.name ?? "the other host"}…`}</p>}
        {failure && <Alert tone="danger">{refusalText(failure)}</Alert>}
        {pub && (
          <p className="text-sm text-muted">
            Its guardian: signing certificate {shortThumb(pub.signingThumbprint)}, encryption certificate {shortThumb(pub.encryptionThumbprint)}.
          </p>
        )}
        {already && <Alert tone="ok">{peer?.name} can already open this virtual machine's TPM. Nothing needs to be done.</Alert>}
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={startVm} onChange={(e) => setStartVm(e.target.checked)} /> Start the virtual machine here when it is done
        </label>
        <p className="text-xs text-muted">
          Until the virtual machine has started again, Roll back in Tasks puts the old key protector back exactly. After it has run, Hyper-V has given the protector new bytes, and the other
          host keeps its access.
        </p>
      </div>
    </ConfirmDialog>
  );
}

/** Runs the grant. Its operation ID is made when the dialog opens and a new one after any refusal, so a second click never starts it twice. */
function useGrant(device: Device) {
  const client = useQueryClient();
  const opId = useRef(crypto.randomUUID());
  return useMutation<unknown, Error, { vm: { id: string; name: string }; peerDeviceId: string; startVm: boolean }>({
    mutationFn: async ({ vm, peerDeviceId, startVm }) => {
      const params = { vmId: vm.id, vmName: vm.name, peerDeviceId, startVm, opId: opId.current };
      const out = await runWinmod<unknown>(device.id, TPM_GRANT, params, confirmText(TPM_GRANT, vm.name));
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data;
    },
    onError: () => {
      opId.current = crypto.randomUUID();
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
}
