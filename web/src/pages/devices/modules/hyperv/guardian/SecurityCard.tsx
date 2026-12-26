import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card } from "../../../../../components/ui";
import { OFFLINE_REASON } from "../core/parts";
import { refusalText } from "../refusals";
import type { VmDetail } from "../types";
import { useWinmodRead } from "../../winmod";
import { GrantDialog } from "./GrantDialog";
import { grantedHost, HOST_GUARDIANS, sameGuardian, shortThumb, TPM_STATUS } from "./tpm";
import type { Guardian, HostGuardians, TpmStatus } from "./types";

/** A guardian of the protector as a person reads it: this host, the host a grant added it for, or its certificate. */
function guardianLabel(g: Guardian, host: HostGuardians | null | undefined): string {
  if (g.encryptionKeyHere) return "This host";
  const here = host?.guardians.find((h) => sameGuardian(h, g));
  const name = here ? (grantedHost(here.name) ?? here.name) : "";
  return name !== "" ? name : `A host with guardian certificate ${shortThumb(g.signingThumbprint)}`;
}

/**
 * Which hosts can open a VM's TPM (ADR-0115 sections 8.1 and 10): the guardians its key protector names, read on this host, and the per-VM
 * grant that lets another host open it without moving a private key. A TPM only this host can open is lost with this host's certificates.
 */
export function SecurityCard({ device, vm }: { device: Device; vm: VmDetail }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const [granting, setGranting] = useState(false);
  const gen2 = vm.generation === 2;
  const read = useWinmodRead<TpmStatus>(device.id, TPM_STATUS, { vmId: vm.id }, gen2);
  const guardians = useWinmodRead<HostGuardians>(device.id, HOST_GUARDIANS, {}, gen2);
  if (!gen2) return null;
  const status = read.data?.data ?? null;
  const failure = read.data?.failure ? refusalText(read.data.failure) : (read.data?.lost ?? null);
  const blocked = vm.clustered
    ? "This virtual machine is clustered. Manage it in Failover Cluster Manager."
    : vm.shielded
      ? "This virtual machine is shielded. EasyRMM does not change it."
      : read.data?.offline
        ? OFFLINE_REASON
        : !canAt("hyperv.trust", at)
          ? "This needs the right to manage trust between hosts."
          : status && status.ownerHere === false
            ? "This host does not own this virtual machine's TPM. Do it on the host that made the TPM."
            : null;
  const opens: Guardian[] = status?.protector.readable && status.protector.owner ? [status.protector.owner, ...status.protector.guardians] : [];
  const labels = [...new Set(opens.map((g) => guardianLabel(g, guardians.data?.data)))];
  return (
    <Card
      title="Security"
      actions={
        status?.needsProtector && status.protector.readable ? (
          <Button size="sm" disabled={blocked !== null} title={blocked ?? undefined} onClick={() => setGranting(true)}>
            Let another host open it
          </Button>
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
      {granting && status && <GrantDialog device={device} vm={vm} status={status} onClose={() => setGranting(false)} />}
    </Card>
  );
}
