import type { Device } from "../../../../../api/types";
import { useWinmodRead } from "../../winmod";
import type { Guardian, HostGuardians, TpmStatus } from "./types";

export const TPM_STATUS = "hyperv.vm_tpm_status";
export const HOST_GUARDIANS = "hyperv.host_guardians";
export const GUARDIAN_EXPORT = "hyperv.guardian_export_public";
export const TPM_GRANT = "hyperv.vm_tpm_grant_host";

/** How old a warmed read may be when a dialog that the server decides on is open: well inside the server's ten minutes. */
const WARM_SECONDS = 120;

export const sameGuardian = (a: Guardian, b: Guardian) =>
  a.signingThumbprint !== "" && a.signingThumbprint.toUpperCase() === b.signingThumbprint.toUpperCase() && a.encryptionThumbprint.toUpperCase() === b.encryptionThumbprint.toUpperCase();

/** The host a guardian a grant added is for: the grant names it "EasyRMM <host> <opId8>". Null for any other name. */
export function grantedHost(name: string): string | null {
  const m = /^EasyRMM ([A-Za-z0-9-]{1,40}) [0-9a-f]{8}$/.exec(name);
  return m ? m[1]! : null;
}

/** A thumbprint, short: its first and last four characters. */
export const shortThumb = (t: string) => (t.length > 12 ? `${t.slice(0, 4)}…${t.slice(-4)}` : t);

/**
 * Whether a host can open a VM's TPM, from its guardian read: it holds the private encryption key of the protector's owner or of one of its
 * guardians. The server's check (hyperv.TPMReads.Verdict) decides; this only shows the answer in the console before it is asked.
 */
export function canOpen(status: TpmStatus, host: HostGuardians): boolean | null {
  if (!status.needsProtector) return true;
  if (!status.protector.readable || !status.protector.owner) return null;
  if (!host.available) return false;
  const named = [status.protector.owner, ...status.protector.guardians];
  if (named.some((g) => host.guardians.some((h) => h.encryptionKeyHere && sameGuardian(g, h)))) return true;
  return host.truncated ? null : false;
}

/**
 * Reads, while a dialog that moves a VM's copy to another host is open, what the server's destination check needs (ADR-0115 section 8.3): the
 * VM's TPM on the host it runs on, the same VM on the destination when it has a copy there (a replica: destHasCopy), and the destination's
 * guardians. The server decides from these reads only, so they must be fresh when Confirm is pressed. Returns whether the destination can open
 * the TPM, or null while that is not known.
 */
export function useWarmTpm(sourceId: string, destId: string, vmId: string, needed: boolean, destHasCopy: boolean) {
  const on = needed && sourceId !== "" && destId !== "" && vmId !== "";
  const source = useWinmodRead<TpmStatus>(sourceId, TPM_STATUS, { vmId }, on, WARM_SECONDS);
  useWinmodRead<TpmStatus>(destId, TPM_STATUS, { vmId }, on && destHasCopy, WARM_SECONDS);
  const dest = useWinmodRead<HostGuardians>(destId, HOST_GUARDIANS, {}, on, WARM_SECONDS);
  if (!on || !source.data?.data || !dest.data?.data) return null;
  return canOpen(source.data.data, dest.data.data);
}

/** The text a replica or failover dialog shows when the other host cannot open the VM's TPM. */
export function cannotOpenText(peer: Device | undefined): string {
  const who = peer?.name ?? "The other host";
  return `${who} cannot open this virtual machine's TPM, so the server will refuse this. Let ${peer?.name ?? "that host"} open it first: the virtual machine's Settings, Security, Let another host open it.`;
}
