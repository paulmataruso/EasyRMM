import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card } from "../../../../../components/ui";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";
import type { VmDetail } from "../types";
import { useWinmodRead } from "../../winmod";
import { CopyDialog } from "./CopyDialog";
import { GrantDialog } from "./GrantDialog";
import { grantedHost, HOST_GUARDIANS, sameGuardian, shortThumb, TPM_STATUS } from "./tpm";
import type { Guardian, HostGuardian, HostGuardians, TpmStatus } from "./types";

/** A guardian of the protector as a person reads it: this host, the host a grant added it for, or its certificate. */
function guardianLabel(g: Guardian, host: HostGuardians | null | undefined): string {
  if (g.encryptionKeyHere) return "This host";
  const here = host?.guardians.find((h) => sameGuardian(h, g));
  const name = here ? (grantedHost(here.name) ?? here.name) : "";
  return name !== "" ? name : `A host with guardian certificate ${shortThumb(g.signingThumbprint)}`;
}

/** The guardian that owns the VM's TPM, when it is this host's own (its keys here, not a copy): the one a copy sends. */
function ownGuardian(status: TpmStatus | null, host: HostGuardians | null | undefined): HostGuardian | null {
  const o = status?.protector.readable ? status.protector.owner : null;
  if (!o || !host) return null;
  return host.guardians.find((h) => h.local && !h.importedByEasyRMM && sameGuardian(h, o)) ?? null;
}

/**
 * Which hosts can open a VM's TPM (ADR-0115 sections 8.1 and 10): the guardians its key protector names, read on this host, and the per-VM
 * grant that lets another host open it without moving a private key. A TPM only this host can open is lost with this host's certificates.
 * The guardian copy (section 8.5) is the fallback: for a VM that cannot be turned off, and for the nodes of a cluster, where the grant is not
 * offered.
 */
export function SecurityCard({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const [dialog, setDialog] = useState<"grant" | "copy" | null>(null);
  const gen2 = vm.generation === 2;
  const read = useWinmodRead<TpmStatus>(device.id, TPM_STATUS, { vmId: vm.id }, gen2);
  const guardians = useWinmodRead<HostGuardians>(device.id, HOST_GUARDIANS, {}, gen2);
  if (!gen2) return null;
  const status = read.data?.data ?? null;
  const owner = ownGuardian(status, guardians.data?.data);
  const failure = read.data?.failure ? refusalText(read.data.failure) : (read.data?.lost ?? null);
  // The copy is blocked the same way as the grant, except for a clustered VM: copying the guardian to the other nodes is how they open it.
  const copyBlocked = vm.shielded
    ? "This virtual machine is shielded. EasyRMM does not change it."
    : read.data?.offline
      ? OFFLINE_REASON
      : !canAt("hyperv.trust", at)
        ? "This needs the right to manage trust between hosts."
        : status && status.ownerHere === false
          ? "This host does not own this virtual machine's TPM. Do it on the host that made the TPM."
          : null;
  const blocked = vm.clustered ? "This virtual machine is clustered: copy this host's guardian to the other nodes of the cluster instead." : copyBlocked;
  const opens: Guardian[] = status?.protector.readable && status.protector.owner ? [status.protector.owner, ...status.protector.guardians] : [];
  const labels = [...new Set(opens.map((g) => guardianLabel(g, guardians.data?.data)))];
  return (
    <Card
      title="Security"
      actions={
        status?.needsProtector && status.protector.readable ? (
          <div className="flex gap-2">
            <Button size="sm" disabled={blocked !== null} title={blocked ?? undefined} onClick={() => setDialog("grant")}>
              Let another host open it
            </Button>
            {owner && (
              <Button
                size="sm"
                variant="ghost"
                disabled={copyBlocked !== null || owner.exportable !== true}
                title={copyBlocked ?? (owner.exportable === true ? "For a virtual machine that cannot be turned off, or for the nodes of a cluster." : "This host's guardian cannot be exported, so it cannot be copied.")}
                onClick={() => setDialog("copy")}
              >
                Copy this host's guardian...
              </Button>
            )}
          </div>
        ) : undefined
      }
    >
      {!status ? (
        <p className="text-sm text-muted">{failure ?? "Reading the virtual machine's TPM…"}</p>
      ) : !status.needsProtector ? (
        <p className="text-sm text-muted">The TPM is off: this virtual machine needs no key to start, here or on another host.</p>
      ) : !status.protector.readable ? (
        <Alert tone="warn">This host could not read the virtual machine's key protector{status.clientAvailable ? "" : ": it has no Host Guardian client"}.</Alert>
      ) : (
        <div className="flex flex-col gap-3">
          <div className="flex flex-wrap items-center gap-2">
            <span className="text-sm">Can be opened on</span>
            {labels.map((l) => (
              <Badge key={l} tone={l === "This host" ? "ok" : "neutral"}>
                {l}
              </Badge>
            ))}
          </div>
          {status.hostCanOpen === false && <Alert tone="danger">This host cannot open this virtual machine's TPM: it will not start here.</Alert>}
          {labels.length === 1 && status.hostCanOpen && (
            <Alert tone="warn">
              Only this host can open this TPM. If its certificates are lost, the virtual machine cannot start anywhere. Let a second host open it, and do it before you replicate or move the
              virtual machine.
            </Alert>
          )}
          {blocked && <p className="text-xs text-muted">{blocked}</p>}
        </div>
      )}
      {dialog === "grant" && status && (
        <GrantDialog device={device} vm={vm} status={status} onClose={() => setDialog(null)} onCopy={owner?.exportable === true ? () => setDialog("copy") : undefined} />
      )}
      {dialog === "copy" && owner && <CopyDialog device={device} guardian={owner} onClose={() => setDialog(null)} />}
    </Card>
  );
}
