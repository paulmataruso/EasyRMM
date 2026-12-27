import { useState } from "react";
import { Boxes, Cpu, MemoryStick, Play, RotateCw, Settings } from "lucide-react";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Badge, Button, Card, EmptyState, InlineError, KeyValueList, StatTile } from "../../../../../components/ui";
import { UsageMeter } from "../../../../../components/Meter";
import { formatNumber, formatSize } from "../../../../../lib/format";
import { ActionDialog } from "../../roles/kit";
import { useWinmodChange, useWinmodRead } from "../../winmod";
import type { HvInventory, HvStatus } from "../types";
import { HostSettingsDialog, type HostSet } from "../host/HostSettingsDialog";
import { RestartServiceDialog } from "../host/RestartServiceDialog";
import { GuardiansCard } from "../guardian/GuardiansCard";
import { MigrationCard } from "../trust/MigrationCard";
import { OFFLINE_REASON } from "./parts";
import { enumText } from "./vmText";

/** The host: its state, capacity and volumes, and what is in the way of managing it (ADR-0099 section 9). */
export function Overview({ device }: { device: Device }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const manage = canAt("hyperv.manage", at);
  const status = useWinmodRead<HvStatus>(device.id, "hyperv.status", {});
  const st = status.data?.data ?? null;
  const ready = st !== null && st.supported && st.tools === "present" && st.serviceState === "running";
  const inventory = useWinmodRead<HvInventory>(device.id, "hyperv.inventory", {}, ready);
  const change = useWinmodChange(device.id, "hyperv");
  const [installing, setInstalling] = useState(false);
  const [settings, setSettings] = useState(false);
  const [restarting, setRestarting] = useState(false);
  const [restartNeeded, setRestartNeeded] = useState(false);
  const [enhancing, setEnhancing] = useState(false);
  const offline = status.data?.offline === true;
  if (!st) return <InlineError error={status.error} />;
  const host = st.host;
  const counts = st.counts;
  return (
    <div className="flex flex-col gap-4">
      {!st.supported && (
        <Alert tone="warn" title="This computer cannot be managed">
          Hyper-V management needs Windows Server 2016 (build 14393) or later with the Hyper-V Virtual Machine Management service installed. This computer reports build {st.osBuild}.
        </Alert>
      )}
      {st.supported && st.tools === "missing" && (
        <Alert tone="warn" title="The Hyper-V PowerShell tools are missing">
          <p>The role is installed, but without these tools EasyRMM cannot read or manage the virtual machines.</p>
          {manage ? (
            <Button
              className="mt-2"
              size="sm"
              variant="primary"
              disabled={offline}
              title={offline ? OFFLINE_REASON : undefined}
              onClick={() => {
                change.reset();
                setInstalling(true);
              }}
            >
              Install Hyper-V PowerShell tools
            </Button>
          ) : (
            <p className="mt-1 text-muted">A Site Administrator can install them from here.</p>
          )}
        </Alert>
      )}
      {st.supported && st.tools === "present" && st.serviceState !== "running" && (
        <Alert tone="danger" title="The Hyper-V service is not running">
          The Virtual Machine Management service is {enumText(st.serviceState).toLowerCase()}. Restart the computer or start the service.
        </Alert>
      )}
      {st.supported && !st.hypervisorPresent && st.tools === "present" && (
        <Alert tone="warn" title="The hypervisor is not running">
          Virtual machines cannot start. Check that virtualization is turned on in the BIOS and that the boot setting <code>hypervisorlaunchtype</code> is Auto, then restart the computer.
        </Alert>
      )}
      {st.cluster.node && (
        <Alert tone="info" title={`Cluster node${st.cluster.name ? `: ${st.cluster.name}` : ""}`}>
          Clustered virtual machines are shown but not changed here. Manage them in Failover Cluster Manager.
        </Alert>
      )}
      {restartNeeded && (
        <Alert tone="warn" title="Restart the Hyper-V service">
          The NUMA spanning setting counts after the Hyper-V service restarts.
          {manage && (
            <Button
              className="ml-2"
              size="sm"
              disabled={offline}
              title={offline ? OFFLINE_REASON : undefined}
              onClick={() => {
                setRestartNeeded(false);
                setRestarting(true);
              }}
            >
              Restart Hyper-V service
            </Button>
          )}
        </Alert>
      )}
      {inventory.data?.data?.truncated && (
        <Alert tone="info">This host has {formatNumber(inventory.data.data.total)} virtual machines. The cluster check works from the first part of the list and the script checks the rest.</Alert>
      )}
      <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <StatTile label="Virtual machines" value={counts ? formatNumber(counts.total ?? 0) : "Unknown"} icon={<Boxes className="size-4" aria-hidden />} hint={counts ? `${formatNumber(counts.off ?? 0)} off` : `Hyper-V service: ${st.serviceState}`} />
        <StatTile label="Running" value={counts ? formatNumber(counts.running ?? 0) : "—"} icon={<Play className="size-4" aria-hidden />} />
        <StatTile label="Processors" value={host ? formatNumber(host.logicalProcessors) : "—"} icon={<Cpu className="size-4" aria-hidden />} hint="logical" />
        <StatTile
          label="Memory"
          value={host ? formatSize(host.memoryBytes) : "—"}
          icon={<MemoryStick className="size-4" aria-hidden />}
          hint={host ? `${formatSize(host.memoryFreeBytes)} free` : undefined}
        />
      </div>
      <div className="grid gap-4 lg:grid-cols-2">
        <Card
          title="Host"
          actions={
            manage && host && ready ? (
              <div className="flex gap-2">
                <Button size="sm" disabled={offline} title={offline ? OFFLINE_REASON : undefined} onClick={() => setSettings(true)}>
                  <Settings className="size-4" aria-hidden />
                  Settings
                </Button>
                <Button size="sm" disabled={offline} title={offline ? OFFLINE_REASON : undefined} onClick={() => setRestarting(true)}>
                  <RotateCw className="size-4" aria-hidden />
                  Restart Hyper-V service
                </Button>
              </div>
            ) : undefined
          }
        >
          <KeyValueList
            items={[
              ["Service", <Badge key="s" tone={st.serviceState === "running" ? "ok" : "danger"}>{enumText(st.serviceState)}</Badge>],
              ["Windows build", `${st.osBuild}${st.serverCore ? " (Server Core)" : ""}`],
              ["Hypervisor", st.hypervisorPresent ? "Running" : "Not running"],
              ["Virtual machine folder", host?.vmPath || "—"],
              ["Virtual disk folder", host?.vhdPath || "—"],
              ["Default VM version", host?.defaultVersion || "—"],
              ["NUMA spanning", host ? (host.numaSpanning ? "On" : "Off") : "—"],
              [
                "Enhanced session",
                host ? (
                  <span key="e" className="inline-flex flex-wrap items-center gap-2">
                    {host.enhancedSession ? "On" : "Off"}
                    {manage && (
                      <Button
                        size="sm"
                        variant="ghost"
                        disabled={offline}
                        title={offline ? OFFLINE_REASON : "Console sessions fill the window when this is on and the virtual machine supports it. Off by default."}
                        onClick={() => {
                          change.reset();
                          setEnhancing(true);
                        }}
                      >
                        {host.enhancedSession ? "Turn off" : "Turn on"}
                      </Button>
                    )}
                  </span>
                ) : (
                  "—"
                ),
              ],
              ["Replica server", st.replicaServer ? (st.replicaServer.enabled ? "On" : "Off") : "—"],
            ]}
          />
        </Card>
        <Card title="Volumes">
          {st.volumes.length === 0 ? (
            <EmptyState compact title="No volumes to show">The host's default folders are read once the tools and the service are there.</EmptyState>
          ) : (
            <div className="flex flex-col gap-3">
              {st.volumes.map((v) => (
                <UsageMeter
                  key={v.path}
                  label={v.path}
                  percent={v.sizeBytes > 0 ? ((v.sizeBytes - v.freeBytes) / v.sizeBytes) * 100 : 0}
                  detail={`${formatSize(v.freeBytes)} free of ${formatSize(v.sizeBytes)}`}
                />
              ))}
              <p className="text-xs text-muted">EasyRMM keeps free space for the virtual machines: Hyper-V pauses all of them on a full disk.</p>
            </div>
          )}
        </Card>
      </div>
      {ready && <MigrationCard device={device} status={st} offline={offline} />}
      {ready && <GuardiansCard device={device} offline={offline} />}
      {settings && host && (
        <HostSettingsDialog
          device={device}
          host={host}
          onClose={() => setSettings(false)}
          onDone={(r: HostSet) => {
            setSettings(false);
            if (r.restartNeeded) setRestartNeeded(true);
          }}
        />
      )}
      {restarting && <RestartServiceDialog device={device} onClose={() => setRestarting(false)} />}
      {enhancing && host && (
        <ActionDialog
          title={host.enhancedSession ? "Turn off the enhanced session mode" : "Turn on the enhanced session mode"}
          label={host.enhancedSession ? "Turn off" : "Turn on"}
          device={device}
          change={change}
          op={{ action: "hyperv.host_enhanced_session", params: { enabled: !host.enhancedSession }, confirmed: true }}
          onClose={() => setEnhancing(false)}
        >
          {host.enhancedSession
            ? `Console sessions of ${device.name} go back to the basic session: the virtual machine's own display size, and no sign-in inside the virtual machine first.`
            : `This changes a Hyper-V setting of ${device.name}. Console sessions then use Hyper-V's enhanced session when the virtual machine supports it (Windows 8.1 or Server 2012 R2 or later with Remote Desktop turned on): you sign in inside the virtual machine and the display fills the window. A virtual machine that does not support it opens the basic session. No virtual machine is restarted or changed, and the change is recorded in the audit log.`}
        </ActionDialog>
      )}
      {installing && (
        <ActionDialog
          title="Install the Hyper-V PowerShell tools"
          label="Install"
          danger
          device={device}
          change={change}
          op={{ action: "hyperv.tools_install", params: {}, confirmed: true }}
          onClose={() => setInstalling(false)}
        >
          This adds the Hyper-V PowerShell module to {device.name}. It does not restart the computer and does not change any virtual machine.
        </ActionDialog>
      )}
    </div>
  );
}
