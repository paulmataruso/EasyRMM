import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, Field, InlineError, Input, Segmented, Spinner } from "../../../../../components/ui";
import { confirmText, runWinmod, useWinmodRead } from "../../winmod";
import { enumText } from "../core/vmText";
import { refusalText } from "../refusals";
import { shortName } from "../replica/useReplica";
import type { VmRow } from "../types";
import type { ClusterRole, ClusterStatus } from "./types";

type How = "shutdown" | "save" | "turn_off";

const HOW_TEXT: Record<How, string> = {
  shutdown: "The guest operating system is asked to shut down, as if from its Start menu. If it has not finished within two minutes, it is left as it is: EasyRMM never turns it off for you.",
  save: "The machine's memory is written to disk. Start role resumes it where it was.",
  turn_off: "This cuts the power, like pulling the plug. Work that is not saved in the guest is lost.",
};

/** The ways a machine in this state can be stopped. Without a state (the Cluster section knows the role's only) all are offered; the node checks. */
function ways(state?: string): { value: How; label: string }[] {
  const all: { value: How; label: string; states: string[] }[] = [
    { value: "shutdown", label: "Shut down", states: ["running"] },
    { value: "save", label: "Save state", states: ["running", "paused"] },
    { value: "turn_off", label: "Turn off", states: ["running", "paused", "running_critical", "paused_critical"] },
  ];
  return all.filter((w) => !state || w.states.includes(state)).map(({ value, label }) => ({ value, label }));
}

interface Stopped {
  done: boolean;
  state: string;
  vmState: string;
}

/**
 * Stop a clustered virtual machine's role (ADR-0115 section 7): shut down the guest, save or turn off, the machine's name typed to
 * confirm. Turning off is its own action, so the console asks for the step-up as for any virtual machine.
 */
export function StopRoleDialog({ device, role, vmState, onClose }: { device: Device; role: Pick<ClusterRole, "groupId" | "vmId" | "name">; vmState?: string; onClose: () => void }) {
  const toast = useToast();
  const client = useQueryClient();
  const options = ways(vmState);
  const [how, setHow] = useState<How>(options[0]?.value ?? "turn_off");
  const [typed, setTyped] = useState("");
  const run = useMutation<Stopped, Error, void>({
    mutationFn: async () => {
      const action = how === "turn_off" ? "hyperv.cluster_role_turn_off" : "hyperv.cluster_role_stop";
      const params = { groupId: role.groupId, vmId: role.vmId, vmName: role.name, ...(how === "turn_off" ? {} : { how }) };
      const out = await runWinmod<Stopped>(device.id, action, params, confirmText(action, role.name));
      if (out.failure) throw new Error(refusalText(out.failure));
      if (out.lost) throw new Error(out.lost);
      return out.data as Stopped;
    },
    onSuccess: (data) => {
      if (data.done) toast.success(`${role.name} is stopped. The cluster starts it again only when you use Start role.`);
      else toast.error(`${role.name} is not stopped yet: the machine is ${enumText(data.vmState).toLowerCase()} and its role ${enumText(data.state).toLowerCase()}. Read the cluster again in a moment.`);
      onClose();
    },
    onSettled: () => client.invalidateQueries({ queryKey: ["winmod", device.id], predicate: (q) => String(q.queryKey[2]).startsWith("hyperv.") }),
  });
  return (
    <Dialog
      open
      onClose={onClose}
      title={`Stop ${role.name}`}
      size="md"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant={how === "turn_off" ? "danger" : "primary"} disabled={typed.trim() !== role.name || !device.online || options.length === 0} loading={run.isPending} onClick={() => run.mutate()}>
            Stop
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <Alert tone="warn">The cluster will not start this virtual machine again, on this node or another, until you start it with Start role in the Cluster section.</Alert>
        {options.length > 1 && <Segmented label="How to stop" options={options} value={how} onChange={setHow} />}
        <p>{HOW_TEXT[how]}</p>
        <Field label={`Type ${role.name} to confirm`}>
          <Input aria-label="Name of the virtual machine" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" />
        </Field>
        <InlineError error={run.error} />
      </div>
    </Dialog>
  );
}

/** The same dialog from a clustered virtual machine's own menu: the role is found in this node's read of the cluster. */
export function StopClusteredVmDialog({ device, vm, onClose }: { device: Device; vm: VmRow; onClose: () => void }) {
  const read = useWinmodRead<ClusterStatus>(device.id, "hyperv.cluster_status", {}, true, 60);
  const c = read.data?.data;
  const role = c?.roles.find((r) => r.vmId.toLowerCase() === vm.id.toLowerCase() && shortName(r.ownerNode) === shortName(c.localNode));
  if (role) return <StopRoleDialog device={device} role={role} vmState={vm.state} onClose={onClose} />;
  const failure = read.data?.failure ? refusalText(read.data.failure) : (read.data?.lost ?? read.error?.message);
  return (
    <Dialog open onClose={onClose} title={`Stop ${vm.name}`} size="sm" footer={<Button variant="primary" onClick={onClose}>Close</Button>}>
      {read.isPending ? <Spinner label="Reading the cluster…" /> : <p className="text-sm">{failure ?? "This node's cluster lists no role of its own for this virtual machine. Look in the Cluster section."}</p>}
    </Dialog>
  );
}
