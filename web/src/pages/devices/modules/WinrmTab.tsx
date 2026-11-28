import { useState } from "react";
import type { Device, WinrmStatus } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { useToast } from "../../../components/Toast";
import { Dialog } from "../../../components/Dialog";
import { Badge, Button, Card, InlineError, KeyValueList, Select, TableWrap, type Tone } from "../../../components/ui";
import { ModuleTab } from "./ModuleTab";
import { Loading, SkeletonKeyValue, SkeletonTable } from "./skeletons";
import { failureText, useWinmodChange, useWinmodRead } from "./winmod";

const SVC_TONE: Record<string, Tone> = { Running: "ok", Stopped: "danger", NotInstalled: "warn" };

type ActiveDialog = null | "enable" | "disable";

export function WinrmTab({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const toast = useToast();
  const configure = canAt("device.configure", { organizationId: device.organizationId, siteId: device.siteId });
  const status = useWinmodRead<WinrmStatus>(device.id, "winrm.status", {});
  const change = useWinmodChange(device.id, "winrm");

  const st = status.data?.data ?? null;
  const failure = status.data?.failure ?? null;
  const lost = status.data?.lost ?? null;
  const loading = !st && !failure && !lost && !status.error;
  const [dialog, setDialog] = useState<ActiveDialog>(null);

  const open = (d: ActiveDialog) => {
    change.reset();
    setDialog(d);
  };
  const close = () => setDialog(null);

  const isRunning = st?.service.state === "Running";
  const hasListeners = (st?.listeners.length ?? 0) > 0;

  return (
    <ModuleTab
      name="WinRM"
      asOf={st ? (status.data?.finishedAt ?? null) : null}
      refreshing={status.isFetching}
      loading={loading}
      skeleton={
        <Loading name="WinRM">
          <SkeletonKeyValue title="Service" rows={2} />
          <SkeletonTable title="Listeners" columns={4} rows={2} />
          <SkeletonKeyValue title="Authentication" rows={4} />
        </Loading>
      }
      offline={status.data?.offline}
      unavailable={failure ? failureText(failure) : (lost ?? undefined)}
    >
      <InlineError error={status.error} />
      {st && (
        <>
          <Card
            title="Service"
            actions={configure && (
              isRunning
                ? <Button size="sm" variant="danger" onClick={() => open("disable")}>Disable</Button>
                : <Button size="sm" variant="primary" onClick={() => open("enable")}>Enable</Button>
            )}
          >
            <KeyValueList
              items={[
                ["Status", <Badge key="s" tone={SVC_TONE[st.service.state] ?? "neutral"}>{st.service.state}</Badge>],
                ["Startup type", st.service.startType || "—"],
              ]}
            />
          </Card>

          {hasListeners && (
            <Card title="Listeners" padded={false}>
              <TableWrap className="rounded-none border-0">
                <table className="table-base">
                  <thead>
                    <tr>
                      <th scope="col">Transport</th>
                      <th scope="col">Port</th>
                      <th scope="col" className="hidden sm:table-cell">Address</th>
                      <th scope="col">Enabled</th>
                    </tr>
                  </thead>
                  <tbody>
                    {st.listeners.map((l, i) => (
                      <tr key={i}>
                        <td className="font-medium">{l.transport}</td>
                        <td>{l.port}</td>
                        <td className="hidden sm:table-cell">{l.address || "*"}</td>
                        <td><Badge tone={l.enabled ? "ok" : "neutral"}>{l.enabled ? "Yes" : "No"}</Badge></td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </TableWrap>
            </Card>
          )}

          {Object.keys(st.auth).length > 0 && (
            <Card title="Authentication">
              <KeyValueList
                items={Object.entries(st.auth).map(([k, v]) => [
                  k,
                  <Badge key={k} tone={v ? "ok" : "neutral"}>{v ? "Enabled" : "Disabled"}</Badge>,
                ])}
              />
            </Card>
          )}

          {st.firewall.length > 0 && (
            <Card title="Firewall Rules" padded={false}>
              <TableWrap className="rounded-none border-0">
                <table className="table-base">
                  <thead>
                    <tr>
                      <th scope="col">Name</th>
                      <th scope="col">Port</th>
                      <th scope="col">Enabled</th>
                      <th scope="col" className="hidden sm:table-cell">Profile</th>
                    </tr>
                  </thead>
                  <tbody>
                    {st.firewall.map((r, i) => (
                      <tr key={i}>
                        <td className="font-medium">{r.name}</td>
                        <td>{r.port}</td>
                        <td><Badge tone={r.enabled ? "ok" : "neutral"}>{r.enabled ? "Yes" : "No"}</Badge></td>
                        <td className="hidden sm:table-cell">{r.profile}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </TableWrap>
            </Card>
          )}

          {!isRunning && !hasListeners && (
            <Card>
              <p className="text-sm text-muted">WinRM is not configured on this device. Enable it to allow remote management.</p>
            </Card>
          )}
        </>
      )}
      {dialog === "enable" && <EnableDialog device={device} change={change} onClose={close} onSuccess={(msg) => { close(); toast.success(msg); }} />}
      {dialog === "disable" && <DisableDialog device={device} change={change} onClose={close} onSuccess={(msg) => { close(); toast.success(msg); }} />}
    </ModuleTab>
  );
}

function EnableDialog({ device, change, onClose, onSuccess }: { device: Device; change: ReturnType<typeof useWinmodChange>; onClose: () => void; onSuccess: (msg: string) => void }) {
  const [transport, setTransport] = useState("HTTP");
  const submit = async () => {
    try {
      await change.mutateAsync({ action: "winrm.enable", params: { transport }, confirm: `winrm.enable:${transport}` });
      onSuccess(`WinRM enabled with ${transport} transport.`);
    } catch {
      // shown inline
    }
  };
  return (
    <Dialog open onClose={onClose} title="Enable WinRM" description={`Enable WinRM on ${device.name} for remote management.`}>
      <div className="space-y-3">
        <div>
          <label htmlFor="transport" className="block text-sm font-medium mb-1">Transport</label>
          <Select id="transport" value={transport} onChange={(e) => setTransport(e.target.value)}>
            <option value="HTTP">HTTP (port 5985)</option>
            <option value="HTTPS">HTTPS (port 5986)</option>
          </Select>
        </div>
        <p className="text-xs text-muted">
          HTTP uses Basic and Negotiate authentication. HTTPS uses a certificate (existing or self-signed) with Negotiate and Certificate authentication.
          Traffic encryption is always enforced regardless of transport.
        </p>
      </div>
      <InlineError error={change.error} />
      <div className="mt-4 flex justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
        <Button variant="primary" loading={change.isPending} onClick={submit}>Enable WinRM</Button>
      </div>
    </Dialog>
  );
}

function DisableDialog({ device, change, onClose, onSuccess }: { device: Device; change: ReturnType<typeof useWinmodChange>; onClose: () => void; onSuccess: (msg: string) => void }) {
  const submit = async () => {
    try {
      await change.mutateAsync({ action: "winrm.disable", params: { deviceName: device.name }, confirm: `winrm.disable:${device.name}` });
      onSuccess("WinRM disabled.");
    } catch {
      // shown inline
    }
  };
  return (
    <Dialog open onClose={onClose} title="Disable WinRM" description={`This will stop the WinRM service, remove listeners and firewall rules on ${device.name}.`}>
      <p className="text-sm text-muted">The device will no longer accept WinRM connections.</p>
      <InlineError error={change.error} />
      <div className="mt-4 flex justify-end gap-2 border-t border-line pt-3">
        <Button onClick={onClose} disabled={change.isPending}>Cancel</Button>
        <Button variant="danger" loading={change.isPending} onClick={submit}>Disable WinRM</Button>
      </div>
    </Dialog>
  );
}
