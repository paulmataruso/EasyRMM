import { useState } from "react";
import { Link } from "react-router";
import type { Device } from "../../../../../api/types";
import { useOrganizations } from "../../../../../api/hooks";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card } from "../../../../../components/ui";
import { enumText } from "../core/vmText";
import { ConfigureHostDialog, Fact, StopReceivingDialog } from "./ReplicaDialogs";
import { healthTone } from "./ReplicationView";
import { UNENCRYPTED_WARNING } from "./types";
import { useReplicaStatus } from "./useReplica";

/**
 * The Replication section of a Hyper-V host: whether this host accepts replicas (and from whom, over what), whether the firewall lets the
 * listener in, and the VMs of this host that replicate. The one organization setting that allows unencrypted replication is shown with it,
 * and changed in the organization's settings (organization.manage).
 */
export function ReplicaSection({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const read = useReplicaStatus(device);
  const orgs = useOrganizations();
  const org = orgs.items.find((o) => o.id === device.organizationId);
  const [configure, setConfigure] = useState(false);
  const [stop, setStop] = useState(false);
  const host = read.data?.data?.host ?? null;
  const allowed = org?.hypervAllowUnencryptedReplica === true;
  const offline = read.data?.offline === true;
  return (
    <div className="flex flex-col gap-4">
      {org && !allowed && (
        <Alert tone="warn" title="Replication is not allowed for this organization">
          Hyper-V Replica over Kerberos is not encrypted on the network, so it is off until an organization administrator allows it
          {org.canManage ? (
            <>
              {" "}
              (<Link to={`/organizations/${org.id}`} className="underline">Organization settings, Allow unencrypted Hyper-V replica and migration traffic</Link>)
            </>
          ) : null}
          . Replication that is already set up keeps running.
        </Alert>
      )}
      {org && allowed && <Alert tone="info">{UNENCRYPTED_WARNING} The organization has allowed it. Every set-up of replication is audited on both hosts.</Alert>}
      <Card
        title="This host as a replica server"
        actions={
          canAt("hyperv.manage", at) ? (
            <div className="flex flex-wrap gap-2">
              <Button size="sm" disabled={offline || !allowed} title={allowed ? undefined : "The organization does not allow unencrypted replication."} onClick={() => setConfigure(true)}>
                Allow this host to receive replicas...
              </Button>
              {host?.enabled && (
                <Button size="sm" disabled={offline} onClick={() => setStop(true)}>
                  Stop receiving replicas...
                </Button>
              )}
            </div>
          ) : undefined
        }
      >
        {host === null ? (
          <p className="text-sm text-muted">{read.isError ? "The replication settings could not be read." : "Reading the replication settings from the computer..."}</p>
        ) : (
          <dl className="grid grid-cols-1 gap-3 sm:grid-cols-3">
            <Fact label="Receives replicas">{host.enabled ? "Yes" : "No"}</Fact>
            <Fact label="Over">{host.enabled ? `${enumText(host.authentication)}, HTTP port ${host.kerberosPort}` : "—"}</Fact>
            <Fact label="Firewall rule for the listener">{!host.firewall.present ? "Missing" : host.firewall.enabled ? "On" : "Off"}</Fact>
            <Fact label="Accepts replicas from">
              {host.allowAnyServer ? "any server" : host.authorizations.length === 0 ? "no server" : host.authorizations.map((a) => a.primary).join(", ")}
            </Fact>
          </dl>
        )}
      </Card>
      <Card title="Replicated virtual machines">
        {host === null || host.vms.length === 0 ? (
          <p className="text-sm text-muted">No virtual machine of this host is replicated.</p>
        ) : (
          <table className="w-full text-sm">
            <thead>
              <tr className="text-left text-xs text-muted">
                <th className="py-1 pr-3 font-medium">Name</th>
                <th className="py-1 pr-3 font-medium">Role</th>
                <th className="py-1 pr-3 font-medium">State</th>
                <th className="py-1 font-medium">Health</th>
              </tr>
            </thead>
            <tbody>
              {host.vms.map((v) => (
                <tr key={v.id} className="border-t border-line">
                  <td className="py-1.5 pr-3">{v.name}</td>
                  <td className="py-1.5 pr-3">{v.mode === "primary" ? "Primary" : v.mode === "replica" ? "Replica" : enumText(v.mode)}</td>
                  <td className="py-1.5 pr-3">{enumText(v.state)}</td>
                  <td className="py-1.5">
                    <Badge tone={healthTone(v.health)}>{enumText(v.health)}</Badge>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        )}
        {host?.truncated && <p className="pt-2 text-xs text-muted">Only the first 100 are shown.</p>}
      </Card>
      {configure && <ConfigureHostDialog device={device} onClose={() => setConfigure(false)} />}
      {stop && host && <StopReceivingDialog device={device} host={host} onClose={() => setStop(false)} />}
    </div>
  );
}
