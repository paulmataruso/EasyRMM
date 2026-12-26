import { useRef, useState } from "react";
import type { Device } from "../../../../../api/types";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, SelectField, TextField } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import type { HvStatus } from "../types";
import { usePeerHosts } from "../replica/useReplica";
import type { TrustGrant } from "./types";
import { useTrustChange, useTrustStatus } from "./useTrust";

type Migration = NonNullable<HvStatus["host"]>["migration"];

const PERFORMANCE: { value: string; label: string }[] = [
  { value: "tcpip", label: "TCP/IP (not encrypted)" },
  { value: "compression", label: "Compression (not encrypted)" },
  { value: "smb", label: "SMB (encrypted only when the destination requires SMB encryption)" },
];
export const performanceName = (v: string) => ({ tcpip: "TCP/IP", compression: "Compression", smb: "SMB" })[v] ?? v;

/** Turns live migration on, or changes how it works (ADR-0115 section 2.4). Kerberos is the only authentication EasyRMM sets. */
export function ConfigureMigrationDialog({ device, migration, smbEncryption, onClose }: { device: Device; migration: Migration; smbEncryption: boolean | null; onClose: () => void }) {
  const change = useTrustChange(device.id, device.name, "hyperv.migration_configure");
  const toast = useToast();
  // A host that was never set up starts with SMB off and compression, Windows' own default.
  const [performance, setPerformance] = useState(PERFORMANCE.some((p) => p.value === migration.performance) ? migration.performance : "compression");
  const [max, setMax] = useState(String(migration.maxMigrations || 2));
  const [network, setNetwork] = useState(migration.enabled ? (migration.networks[0] ?? "") : "");
  const [encrypt, setEncrypt] = useState(smbEncryption === true);
  const n = Number(max);
  const ready = Number.isInteger(n) && n >= 1 && n <= 8 && (network.trim() === "" || /^[0-9a-fA-F.:]+\/\d{1,3}$/.test(network.trim()));
  const sendEncryption = performance === "smb" && smbEncryption !== null && encrypt !== smbEncryption;
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={migration.enabled ? "Change live migration" : "Set up live migration"}
      confirmLabel="Save"
      confirmText={ready ? device.name : `${device.name} `}
      loading={change.isPending}
      error={change.error}
      onConfirm={() =>
        change.mutate(
          { enabled: true, performance, maxMigrations: n, ...(network.trim() ? { network: network.trim() } : {}), ...(sendEncryption ? { requireSmbEncryption: encrypt } : {}) },
          {
            onSuccess: () => {
              toast.success("Live migration is set up.");
              onClose();
            },
          },
        )
      }
    >
      <div className="flex flex-col gap-3">
        <p>
          {device.name} will move virtual machines with Kerberos. Two Windows firewall rules are turned on: inbound file sharing (SMB, TCP 445), which
          a move needs to copy disks to this computer, and Hyper-V&apos;s migration listener.
        </p>
        <SelectField label="Send memory with" value={performance} onChange={(e) => setPerformance(e.target.value)}>
          {PERFORMANCE.map((p) => (
            <option key={p.value} value={p.value}>
              {p.label}
            </option>
          ))}
        </SelectField>
        {performance === "smb" && smbEncryption !== null && (
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" className="mt-1" checked={encrypt} onChange={(e) => setEncrypt(e.target.checked)} />
            <span>
              Require SMB encryption on this computer
              <span className="block text-xs text-muted">
                This is a setting of the whole file server of {device.name}: every file share on it then needs encryption, and computers that cannot encrypt
                lose access.
              </span>
            </span>
          </label>
        )}
        <TextField label="Moves at the same time" type="number" min={1} max={8} value={max} onChange={(e) => setMax(e.target.value)} />
        <TextField
          label="Only over this network"
          hint="An address and prefix length, such as 192.168.10.0/24. Empty means any network."
          value={network}
          onChange={(e) => setNetwork(e.target.value)}
          spellCheck={false}
          autoComplete="off"
        />
      </div>
    </ConfirmDialog>
  );
}

export function DisableMigrationDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const change = useTrustChange(device.id, device.name, "hyperv.migration_configure");
  const toast = useToast();
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title="Turn off live migration"
      confirmLabel="Turn off"
      tone="danger"
      confirmText={device.name}
      loading={change.isPending}
      error={change.error}
      onConfirm={() =>
        change.mutate(
          { enabled: false },
          {
            onSuccess: () => {
              toast.success("Live migration is off.");
              onClose();
            },
          },
        )
      }
    >
      Virtual machines can no longer be moved to or from {device.name}. The settings and firewall rules EasyRMM changed here are put back as they were before.
    </ConfirmDialog>
  );
}

/**
 * Lets another host move virtual machines to this one, for some hours (ADR-0115 section 2.3). The other host is read while the dialog is open:
 * the server takes its computer account from that read, and this computer checks it in Active Directory.
 */
export function TrustHostDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const peers = usePeerHosts(device);
  const [peerId, setPeerId] = useState("");
  const [hours, setHours] = useState("4");
  const grantId = useRef(crypto.randomUUID());
  const change = useTrustChange(device.id, device.name, "hyperv.host_trust_grant");
  const toast = useToast();
  const peer = peers.find((p) => p.id === peerId);
  const read = useTrustStatus(peerId, peerId !== "");
  const seen = peerId !== "" ? (read.data?.data ?? null) : null;
  const usable = seen !== null && seen.computerSid !== "" && read.data?.offline !== true;
  let note: string | null = null;
  if (peer) {
    if (read.data?.offline) note = `${peer.name} is offline, so its computer account cannot be read.`;
    else if (read.data?.failure) note = `${peer.name} could not be read: ${read.data.failure.message}`;
    else if (seen && !seen.domainMember) note = `${peer.name} is not a member of an Active Directory domain.`;
    else if (seen && seen.computerSid === "") note = `${peer.name} could not name its computer account. Check that it reaches a domain controller.`;
    else if (!seen) note = read.data?.lost ?? `Reading ${peer.name}…`;
  }
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`Trust a host on ${device.name}`}
      confirmLabel="Trust"
      confirmText={usable ? device.name : `${device.name} `}
      loading={change.isPending}
      error={change.error}
      onConfirm={() =>
        change.mutate(
          { peerDeviceId: peerId, grantId: grantId.current, hours: Number(hours) },
          {
            onSuccess: () => {
              toast.success(`${peer?.name ?? "The host"} is trusted on ${device.name}.`);
              onClose();
            },
            // A refused request is done with: the next one is a new grant.
            onError: () => {
              grantId.current = crypto.randomUUID();
            },
          },
        )
      }
    >
      <div className="flex flex-col gap-3">
        <SelectField label="Host to trust" value={peerId} onChange={(e) => setPeerId(e.target.value)} hint="The Hyper-V host virtual machines will move from.">
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        <SelectField label="For" value={hours} onChange={(e) => setHours(e.target.value)}>
          {["1", "4", "8", "12", "24"].map((h) => (
            <option key={h} value={h}>
              {h === "1" ? "1 hour" : `${h} hours`}
            </option>
          ))}
        </SelectField>
        {note && <p className="text-sm text-muted">{note}</p>}
        {peer && usable && (
          <Alert tone="warn">
            {peer.name}&apos;s computer account is added to Hyper-V Administrators on {device.name}: anything running as SYSTEM on {peer.name} can then manage
            every virtual machine here, until the time is up. {device.name} removes it by itself, after any Hyper-V operation still running has ended.
          </Alert>
        )}
      </div>
    </ConfirmDialog>
  );
}

export function RevokeTrustDialog({ device, grant, onClose }: { device: Device; grant: TrustGrant; onClose: () => void }) {
  const change = useTrustChange(device.id, device.name, "hyperv.host_trust_revoke");
  const toast = useToast();
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={`End the trust in ${grant.peerName}`}
      confirmLabel="End trust"
      tone="danger"
      confirmText={device.name}
      loading={change.isPending}
      error={change.error}
      onConfirm={() =>
        change.mutate(
          { peerDeviceId: grant.peerDeviceId, grantId: grant.grantId },
          {
            onSuccess: () => {
              toast.success(`The trust in ${grant.peerName} has ended.`);
              onClose();
            },
          },
        )
      }
    >
      {grant.added
        ? `${grant.peerName}'s computer account is removed from Hyper-V Administrators on ${device.name} now, not at ${formatDateTime(grant.expiresAt)}.`
        : `${grant.peerName}'s computer account was in Hyper-V Administrators before EasyRMM trusted it, so it stays there. Only EasyRMM's record of the trust is removed.`}
    </ConfirmDialog>
  );
}
