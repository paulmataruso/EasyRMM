import { useState, type ReactNode } from "react";
import type { Device } from "../../../../../api/types";
import { ConfirmDialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Field, SelectField, TextField } from "../../../../../components/ui";
import { cannotOpenText, useWarmTpm } from "../guardian/tpm";
import { UNENCRYPTED_WARNING, type ReplicaHostStatus } from "./types";
import { checkPrimaryPrepared, peerFor, ReplicaRefusal, shortName, useReplicaRun, usePeerHosts, useWarmPeerStatus } from "./useReplica";

interface VmRef {
  id: string;
  name: string;
}

/** The common shape: a typed confirmation of the VM's name (or the computer's), the refusal in the dialog, a toast when it is started. */
export function ReplicaConfirm({ device, action, subject, params, title, confirmLabel, tone, ready = true, toast, precheck, confirmPhrase, acks, onRefusal, children, onClose }: {
  device: Device;
  action: string;
  subject: string;
  params: Record<string, unknown>;
  title: string;
  confirmLabel: string;
  tone?: "primary" | "danger";
  ready?: boolean;
  toast: string;
  /**
   * An optional last check run when Confirm is pressed, before the job is started: it returns a refusal text to show in the dialog (and no job
   * is started), or null to go ahead. The switch-over uses it to read the primary afresh first (F1); the other actions pass nothing.
   */
  precheck?: () => Promise<string | null>;
  /**
   * confirmPhrase is what the operator must type to enable Confirm, when it is not the subject (the break-glass forced cancel makes them type the
   * risk acknowledgement instead). acks are the extra confirmations sent with the job beyond the base typed one (F6, ADR-0117).
   */
  confirmPhrase?: string;
  acks?: string[];
  /** Told the code of a refusal of the host. */
  onRefusal?: (code: string) => void;
  children: ReactNode;
  onClose: () => void;
}) {
  const run = useReplicaRun(device, action);
  const t = useToast();
  const [checking, setChecking] = useState(false);
  const [refusal, setRefusal] = useState<Error | null>(null);
  const phrase = confirmPhrase ?? subject;
  const fire = () =>
    run.mutate(
      { params, subject, acks },
      {
        onSuccess: () => {
          t.success(toast);
          onClose();
        },
        onError: (e) => {
          if (e instanceof ReplicaRefusal) onRefusal?.(e.code);
        },
      },
    );
  const onConfirm = async () => {
    setRefusal(null);
    if (precheck) {
      setChecking(true);
      let stop: string | null;
      try {
        stop = await precheck();
      } finally {
        setChecking(false);
      }
      if (stop !== null) {
        setRefusal(new Error(stop));
        return;
      }
    }
    fire();
  };
  return (
    <ConfirmDialog
      open
      onClose={onClose}
      title={title}
      confirmLabel={confirmLabel}
      tone={tone ?? "primary"}
      // The dialog trims what is typed, so a text that ends in a space can never be typed: the button stays off until the form is ready.
      confirmText={ready ? phrase : `${phrase} `}
      loading={checking || run.isPending}
      error={refusal ?? run.error}
      onConfirm={onConfirm}
    >
      {children}
      {checking && <p className="mt-3 text-sm text-muted">Re-checking the primary…</p>}
    </ConfirmDialog>
  );
}

const FREQUENCIES: { value: string; label: string }[] = [
  { value: "30", label: "Every 30 seconds" },
  { value: "300", label: "Every 5 minutes" },
  { value: "900", label: "Every 15 minutes" },
];

/** Turns replication on for a VM: the other host, the name it is known by, how often, how many recovery points. The organization must allow it. */
export function EnableDialog({ device, vm, onClose }: { device: Device; vm: VmRef; onClose: () => void }) {
  const peers = usePeerHosts(device);
  const [peerId, setPeerId] = useState("");
  const [server, setServer] = useState("");
  const [freq, setFreq] = useState("300");
  const [points, setPoints] = useState("0");
  const peer = peers.find((p) => p.id === peerId);
  // The replica must be able to open the VM's TPM there (ADR-0115 section 6.4): the server checks it on these reads, taken while this is open.
  const opens = useWarmTpm(device.id, peerId, vm.id, true, false);
  const n = Number(points);
  const ready = peer !== undefined && server.trim() !== "" && shortName(server) === shortName(peer.name) && Number.isInteger(n) && n >= 0 && n <= 24;
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_enable"
      subject={vm.name}
      ready={ready}
      params={{ vmId: vm.id, vmName: vm.name, peerDeviceId: peerId, replicaServer: server.trim(), frequencySeconds: freq, recoveryPoints: n, compression: true }}
      title={`Replicate ${vm.name}`}
      confirmLabel="Turn on replication"
      toast={`Turning on replication of ${vm.name}. Follow it in Tasks.`}
      onClose={onClose}
    >
      <div className="flex flex-col gap-3">
        <Alert tone="warn">{UNENCRYPTED_WARNING} The organization has allowed it. Replicate over a network you trust, or wait for certificate-based replication.</Alert>
        <SelectField
          label="Replicate to"
          value={peerId}
          onChange={(e) => {
            setPeerId(e.target.value);
            const p = peers.find((x) => x.id === e.target.value);
            if (p) setServer(p.name);
          }}
          hint="The other Hyper-V host must already accept replicas from this one (Allow this host to receive replicas, on that host)."
        >
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        <TextField
          label="Its name for Kerberos"
          value={server}
          onChange={(e) => setServer(e.target.value)}
          hint="The full name, such as hv2.corp.example, when the hosts are in a domain. It must be the computer chosen above."
          error={peer && server.trim() !== "" && shortName(server) !== shortName(peer.name) ? "That is not the chosen computer's name." : null}
          autoComplete="off"
        />
        <SelectField label="Send changes" value={freq} onChange={(e) => setFreq(e.target.value)}>
          {FREQUENCIES.map((f) => (
            <option key={f.value} value={f.value}>
              {f.label}
            </option>
          ))}
        </SelectField>
        <TextField label="Extra recovery points" type="number" min={0} max={24} value={points} onChange={(e) => setPoints(e.target.value)} hint="0 keeps only the latest copy." />
        {opens === false && <Alert tone="danger">{cannotOpenText(peer)}</Alert>}
      </div>
    </ReplicaConfirm>
  );
}

/** Makes this host accept replicas from one primary server, over Kerberos (HTTP, port 80). The organization must allow it. */
export function ConfigureHostDialog({ device, onClose }: { device: Device; onClose: () => void }) {
  const peers = usePeerHosts(device);
  const [primary, setPrimary] = useState("");
  const [folder, setFolder] = useState("");
  const ready = primary.trim() !== "" && /^[A-Za-z]:\\/.test(folder.trim());
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_configure_host"
      subject={device.name}
      ready={ready}
      params={{ device: device.name, primaryServer: primary.trim(), storagePath: folder.trim() }}
      title="Allow this host to receive replicas"
      confirmLabel="Allow replicas"
      toast="Setting up this host to receive replicas. Follow it in Tasks."
      onClose={onClose}
    >
      <div className="flex flex-col gap-3">
        <Alert tone="warn">{UNENCRYPTED_WARNING} The organization has allowed it.</Alert>
        <p>
          This turns on the replication server of {device.name} for Kerberos over HTTP (port 80), allows the primary server below and turns on Hyper-V&apos;s own firewall rule for
          it. Certificate replication that is already set up is kept. Nothing else is changed.
        </p>
        <TextField
          label="Primary server"
          value={primary}
          onChange={(e) => setPrimary(e.target.value)}
          list="replica-primary-servers"
          hint="The full name of the host whose machines replicate here, such as hv1.corp.example."
          autoComplete="off"
        />
        <datalist id="replica-primary-servers">
          {peers.map((p) => (
            <option key={p.id} value={p.name} />
          ))}
        </datalist>
        <TextField label="Folder for replicas" value={folder} onChange={(e) => setFolder(e.target.value)} placeholder="D:\Replicas" hint="An existing folder on this computer." autoComplete="off" />
      </div>
    </ReplicaConfirm>
  );
}

/**
 * Undoes "Allow this host to receive replicas". The host refuses while it holds replicas; those the last read showed are named here, so the
 * button stays off without a round-trip. A server EasyRMM did not set up is known only to the host (it reads its own journal): its refusal makes the
 * dialog ask, and then only the replication server is turned off.
 */
export function StopReceivingDialog({ device, host, onClose }: { device: Device; host: ReplicaHostStatus; onClose: () => void }) {
  const inTheWay = host.vms.filter((v) => v.mode === "replica" || v.mode === "extended_replica" || v.state === "prepared_for_failover").map((v) => v.name);
  const [notOurs, setNotOurs] = useState(false);
  const [confirmed, setConfirmed] = useState(false);
  const others = host.allowAnyServer || host.authorizations.some((a) => a.trustGroup !== "EasyRMM");
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_unconfigure_host"
      subject={device.name}
      ready={inTheWay.length === 0 && (!notOurs || confirmed)}
      params={{ device: device.name, ...(notOurs && confirmed ? { notOurs: true } : {}) }}
      onRefusal={(code) => code === "replica_not_ours" && setNotOurs(true)}
      title="Stop this host receiving replicas"
      confirmLabel="Stop receiving"
      tone="danger"
      toast="Stopping this host receiving replicas. Follow it in Tasks."
      onClose={onClose}
    >
      <div className="flex flex-col gap-3">
        {notOurs ? (
          <>
            <Alert tone="warn">
              EasyRMM did not set up replication on {device.name}. This will only turn the replication server off: the allowed primary servers, authentication, storage folders
              and firewall rules are left as they are.
            </Alert>
            <label className="flex items-center gap-2 text-sm">
              <input type="checkbox" checked={confirmed} onChange={(e) => setConfirmed(e.target.checked)} />
              Turn off the replication server that EasyRMM did not set up
            </label>
          </>
        ) : (
          <>
            <p>
              This undoes what Allow this host to receive replicas changed on {device.name}: the primary servers EasyRMM allowed are removed, and the replication server and
              the firewall rule go back to how they were. Folders and virtual machines are not touched.
            </p>
            {others && <Alert tone="warn">This host also has replication settings that EasyRMM did not make. They are kept, so it may go on receiving replicas.</Alert>}
          </>
        )}
        {inTheWay.length > 0 && <Alert tone="danger">Remove replication from these virtual machines first: {inTheWay.join(", ")}.</Alert>}
      </div>
    </ReplicaConfirm>
  );
}

/** A test failover (a copy of the replica is started, and the replica goes on), or the end of it (the test machine is removed). */
export function TestDialog({ device, vm, stop, onClose }: { device: Device; vm: VmRef; stop: boolean; onClose: () => void }) {
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_failover_test"
      subject={vm.name}
      params={{ vmId: vm.id, vmName: vm.name, mode: stop ? "stop" : "start" }}
      title={stop ? `End the test of ${vm.name}` : `Test the replica of ${vm.name}`}
      confirmLabel={stop ? "End the test" : "Start the test"}
      tone={stop ? "danger" : "primary"}
      toast={stop ? "The test machine is removed." : "The test machine is made. Start it from the list of virtual machines."}
      onClose={onClose}
    >
      {stop ? (
        <p>Hyper-V removes the test virtual machine it made from this replica. The replica itself, and its replication, are not touched.</p>
      ) : (
        <p>Hyper-V makes a separate test virtual machine from the latest copy. The replica goes on receiving changes and nothing is switched over. End the test when you are done.</p>
      )}
    </ReplicaConfirm>
  );
}

/** The first part of a planned failover (on the primary): the guest is shut down and the last changes are sent. Or its cancelling. */
export function PlannedDialog({ device, vm, cancel, onClose }: { device: Device; vm: VmRef; cancel: boolean; onClose: () => void }) {
  const peers = usePeerHosts(device);
  const [peerId, setPeerId] = useState("");
  const [start, setStart] = useState(true);
  const [force, setForce] = useState(false);
  useWarmPeerStatus(peerId, cancel);
  // The replica host starts the VM's copy after the failover: it must be able to open its TPM (ADR-0115 section 8.3). A cancel moves nothing.
  const opens = useWarmTpm(device.id, peerId, vm.id, !cancel, true);
  // F6 (ADR-0117): a forced cancel sends the typed risk acknowledgement, distinct from the base confirmation, so the server overrides only its
  // can't-confirm refusal (never positive evidence the partner switched over). The operator types it in place of the VM name.
  const riskAck = `SPLIT-BRAIN ${vm.name}`;
  const forcing = cancel && force;
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_failover_planned"
      subject={vm.name}
      ready={peerId !== ""}
      confirmPhrase={forcing ? riskAck : undefined}
      acks={forcing ? [riskAck] : undefined}
      params={{ vmId: vm.id, vmName: vm.name, peerDeviceId: peerId, mode: cancel ? "cancel" : "prepare", ...(cancel ? { startAfter: start } : {}) }}
      title={cancel ? `Cancel the failover of ${vm.name}` : `Planned failover of ${vm.name}, part 1 of 2`}
      confirmLabel={cancel ? "Cancel the failover" : "Prepare the failover"}
      tone={cancel ? (forcing ? "danger" : "primary") : "danger"}
      toast={cancel ? "Cancelling the failover. Follow it in Tasks." : "Preparing the failover. Follow it in Tasks."}
      onClose={onClose}
    >
      <div className="flex flex-col gap-3">
        {cancel ? (
          <p>The preparation is cancelled and the replication goes on as before. This is possible only until the switch-over has started on the other host.</p>
        ) : (
          <>
            <p>
              The guest is shut down, then the last changes are sent to the replica, so nothing is lost. <strong>{vm.name} is off from now on.</strong> Nothing is switched over yet:
              when this has finished, run part 2 on the replica host. Until then you can cancel.
            </p>
            <Alert tone="warn">If the guest does not shut down within a quarter of an hour the operation stops and waits for you. It is never turned off for you.</Alert>
          </>
        )}
        <SelectField label="The replica host" value={peerId} onChange={(e) => setPeerId(e.target.value)} hint="The computer that holds the replica.">
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        {opens === false && <Alert tone="danger">{cannotOpenText(peers.find((p) => p.id === peerId))}</Alert>}
        {cancel && (
          <>
            <label className="flex items-center gap-2 text-sm">
              <input type="checkbox" checked={start} onChange={(e) => setStart(e.target.checked)} /> Start the virtual machine again
            </label>
            <label className="flex items-center gap-2 text-sm">
              <input type="checkbox" checked={force} onChange={(e) => setForce(e.target.checked)} /> The replica host is unreachable (force the cancel)
            </label>
            {force && (
              <Alert tone="danger">
                Forcing restarts {vm.name} on this host without confirming the replica host. If that host has already switched over, this runs two copies of {vm.name} at once — split-brain
                and data loss. Only force this when you are certain the replica host is down and has not failed over. Type <strong>{riskAck}</strong> below to confirm.
              </Alert>
            )}
          </>
        )}
      </div>
    </ReplicaConfirm>
  );
}

/** The second part of a planned failover (on the replica host: fail over, then reverse), or only the reversal of a failover that has happened. */
export function ReverseDialog({ device, vm, switchOver, primaryServer, onClose }: { device: Device; vm: VmRef; switchOver: boolean; primaryServer: string; onClose: () => void }) {
  const peers = usePeerHosts(device);
  const guess = peerFor(primaryServer, peers)?.id ?? "";
  const [peerId, setPeerId] = useState(guess);
  const [startVm, setStartVm] = useState(true);
  useWarmPeerStatus(peerId, switchOver);
  // A switch-over starts the VM's copy on this host: this host must be able to open its TPM (ADR-0115 section 8.3), read on both hosts.
  const opens = useWarmTpm(peerId, device.id, vm.id, switchOver, true);
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_reverse"
      subject={vm.name}
      ready={peerId !== ""}
      // A switch-over pre-checks the primary at confirm time and shows the refusal in the dialog unless it is a prepared, powered-off primary (F1).
      // This is only an advisory hint to spare a round-trip; the server takes its OWN authoritative read before failing over (ADR-0117). A plain reversal does not.
      precheck={switchOver && peerId !== "" ? () => checkPrimaryPrepared(peerId, vm.id) : undefined}
      params={{ vmId: vm.id, vmName: vm.name, peerDeviceId: peerId, switchOver, startVm }}
      title={switchOver ? `Planned failover of ${vm.name}, part 2 of 2` : `Reverse the replication of ${vm.name}`}
      confirmLabel={switchOver ? "Switch over" : "Reverse the replication"}
      tone="danger"
      toast={switchOver ? "Switching over. Follow it in Tasks." : "Reversing the replication. Follow it in Tasks."}
      onClose={onClose}
    >
      <div className="flex flex-col gap-3">
        {switchOver ? (
          <p>
            This host takes over {vm.name}, and the replication is reversed so that the old primary becomes the replica. It works only after part 1 has finished on the primary host. You can
            cancel until the reversal has started.
          </p>
        ) : (
          <p>The virtual machine has failed over to this host. The replication is reversed, so that the old primary becomes the replica. This cannot be undone from here.</p>
        )}
        <SelectField label="The old primary host" value={peerId} onChange={(e) => setPeerId(e.target.value)}>
          <option value="">Choose a computer</option>
          {peers.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name}
            </option>
          ))}
        </SelectField>
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={startVm} onChange={(e) => setStartVm(e.target.checked)} /> Start the virtual machine here
        </label>
        {opens === false && <Alert tone="danger">{cannotOpenText(device)}</Alert>}
      </div>
    </ReplicaConfirm>
  );
}

/** Removes the replication of a VM, and nothing else: the virtual machine, its disks and its virtual TPM stay exactly as they are. */
export function RemoveDialog({ device, vm, onClose }: { device: Device; vm: VmRef; onClose: () => void }) {
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_remove"
      subject={vm.name}
      params={{ vmId: vm.id, vmName: vm.name }}
      title={`Remove the replication of ${vm.name}`}
      confirmLabel="Remove the replication"
      tone="danger"
      toast="The replication is removed."
      onClose={onClose}
    >
      <p>
        The replication of this virtual machine stops. The virtual machine itself, its files and its virtual TPM are not touched, and the other host keeps its copy as an ordinary virtual
        machine. EasyRMM never deletes it.
      </p>
    </ReplicaConfirm>
  );
}

/** A read-only line used by the views: a label and its value. */
export function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <Field label={label}>
      <div className="text-sm text-fg">{children}</div>
    </Field>
  );
}

/** Pauses the sending of changes to the replica. */
export function SuspendDialog({ device, vm, onClose }: { device: Device; vm: VmRef; onClose: () => void }) {
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_suspend"
      subject={vm.name}
      params={{ vmId: vm.id, vmName: vm.name }}
      title={`Suspend the replication of ${vm.name}`}
      confirmLabel="Suspend"
      toast="The replication is suspended."
      onClose={onClose}
    >
      <p>
        No more changes are sent to the replica until you resume. The virtual machine goes on running, and the replica keeps the copy it has, which gets older the longer the replication is
        suspended.
      </p>
    </ReplicaConfirm>
  );
}

/** Starts the resynchronization Hyper-V is waiting to be told to do. */
export function ResyncDialog({ device, vm, onClose }: { device: Device; vm: VmRef; onClose: () => void }) {
  return (
    <ReplicaConfirm
      device={device}
      action="hyperv.replica_resync"
      subject={vm.name}
      params={{ vmId: vm.id, vmName: vm.name }}
      title={`Resynchronize the replica of ${vm.name}`}
      confirmLabel="Resynchronize"
      toast="Resynchronizing. Hyper-V does the work; the replication's state shows how far it is."
      onClose={onClose}
    >
      <p>
        Hyper-V compares both copies and sends what differs. It reads the whole of both disks, so it can take long and load the storage of both hosts. The virtual machine goes on running.
      </p>
    </ReplicaConfirm>
  );
}
