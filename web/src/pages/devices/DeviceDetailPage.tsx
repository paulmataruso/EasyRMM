import { Link, useParams } from "react-router";
import { Boxes, ClipboardCheck, Clock, Cpu, DatabaseBackup, FileText, Flame, History, KeyRound, LayoutDashboard, ListTree, LockKeyhole, MoveRight, Package, Play, ScrollText, Server, Settings, ShieldCheck, ShieldHalf, ShieldPlus, SlidersHorizontal, Tag, Terminal, Workflow, Wrench, type LucideIcon } from "lucide-react";
import { useState } from "react";
import { useApi, useList } from "../../api/hooks";
import { BmcCard } from "./BmcCard";
import type { AuditEntry, Device, DeviceRoles, JobRun, PatchStatus, RemoteKind } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { MenuButton } from "../../components/Menu";
import { DeviceStatusBadge, REMOTE_KIND_NAMES } from "../../components/StatusBadges";
import { Alert, Card, CompactableButton, EmptyState, ErrorState, KeyValueList, PageHeader, Select, Spinner, VerticalTabs, cx } from "../../components/ui";
import { SideNav } from "../../components/sideNavSlot";
import { PagesPanel } from "../docs/PagesPanel";
import { formatDateTime, formatRelative } from "../../lib/format";
import { useUrlState } from "../../lib/urlState";
import { useFitsInline } from "../../lib/useFitsInline";
import { MoveDialog } from "../../nav/MoveDialog";
import { RunStatusBadge } from "../scripts/parts";
import { RunScriptDialog } from "../scripts/RunScriptDialog";
import { cannotRunReason, isOpen } from "../scripts/scriptText";
import { HardwarePanel } from "./DeviceHardware";
import { HealthCard, PerformanceCard, useDeviceInventory } from "./DeviceHealth";
import { DeviceHelpRequests } from "../helpdesk/DeviceHelpRequests";
import { DeviceAlertsCard } from "../alerts/DeviceAlertsCard";
import { DeviceSuppressionsCard } from "../alerts/DeviceSuppressionsCard";
import { SoftwarePanel } from "./DeviceSoftware";
import { DeviceSoftwarePolicies } from "../software/DeviceSoftwarePolicies";
import { PatchesPanel } from "./DevicePatches";
import { HardeningPanel } from "./DeviceHardening";
import { PosturePanel } from "./PosturePanel";
import { PostureHistory } from "./PostureHistory";
import { WindowsHardeningPanel } from "../hardening/WindowsHardening";
import { LinuxFirewallPanel } from "./DeviceLinuxFirewall";
import { SshTab } from "./ssh/SshTab";
import { AgentLogsPanel } from "./DeviceLogs";
import { AssetPanel } from "../assets/AssetPanel";
import { RegistryPanel } from "./registry/RegistryTab";
import { EventLogsTab } from "./eventlog/EventLogsTab";
import { DefenderPanel } from "./DeviceDefender";
import { InventoryHistoryPanel } from "./DeviceInventoryHistory";
import { platformName } from "./platform";
import { allowedKinds, KIND_ICONS, unavailableReason } from "./remote";
import { AgentLine } from "./agentUpdate";
import { DeviceKindDialog, kindText } from "./DeviceKindDialog";
import { RemovalBanner, RemoveDeviceButton, ReplacedBanner } from "./deviceRemoval";
import { useGuestRows } from "./modules/hyperv/links/GuestOverview";
import { HyperVHoldBadge } from "./modules/hyperv/tasks/HoldBadge";
import { PatchingAgentCard } from "./patchingAgent";
import { canRepair, RepairButton, RepairStatus } from "./remoteRepair";
import { RestartAgentButton } from "./restartAgent";
import { AgentTrustCard } from "./DeviceTrust";
import { AgentKeyCard } from "./DeviceJobKey";
import { RemoteDesktopButton } from "./remoteApp/RemoteDesktopDialog";
import { useSessionOpeners } from "./sessionMenu";
import { DeviceCompliance, useComplianceEnabled } from "../compliance/DeviceCompliance";
import { ModuleOff } from "./modules/ModuleTab";
import { DEVICE_MODULE_TABS, moduleTabState } from "./modules/moduleTabs";
import { LinuxTimeTab } from "./modules/LinuxTimeTab";
import { NtpTab } from "./modules/NtpTab";
import { LapsTab } from "./modules/LapsTab";
import { LocalPolicyTab } from "./modules/LocalPolicyTab";
import { WinrmTab } from "./modules/WinrmTab";
import { DeviceFirewall } from "./DeviceFirewall";
import { DeviceWinUtil } from "./DeviceWinUtil";
import { DeviceSettingsTab } from "../agentsettings/DeviceSettingsTab";
import { CapturePanel } from "./DeviceCapture";

/** The remote-access part of a device, in a few words, and what it means when that is not obvious. */
export function remoteAccessState(
  d: Pick<Device, "remoteAgent" | "remoteOnline" | "agent" | "platform">,
  enabled: boolean,
): { label: string; hint?: string } {
  if (!enabled) return { label: "Turned off on this server" };
  if (d.remoteAgent) return { label: d.remoteOnline ? "Connected" : "Not connected" };
  if (d.agent) {
    const status =
      d.platform === "windows" ? "“& \"$env:ProgramFiles\\EasyRMM\\Agent\\easyrmm-agent.exe\" status” in PowerShell as administrator" : "“sudo easyrmm-agent status”";
    return {
      label: "Not set up yet",
      hint: `The EasyRMM agent installs MeshAgent shortly after enrolling. If this lasts, run ${status} on the device.`,
    };
  }
  return { label: "Not installed" };
}

/** What is known about a MeshAgent that is not connected while its device checks in (ADR-0069). */
function NotConnected({ device: d }: { device: Device }) {
  const r = d.remote;
  return (
    <>
      The device is checking in, but its MeshAgent is not connected to MeshCentral
      {r?.reason === "not_connected" && r.since ? <> (since <span title={formatDateTime(r.since)}>{formatRelative(r.since)}</span>)</> : ""}. Remote sessions can
      start once it reconnects; this page checks every 30 seconds.
      {r?.host && r.reason === "other_server" && <span className="mt-1 block text-muted">Its settings name {r.host}.</span>}
      {r?.error && <span className="mt-1 block break-words text-muted">Last error on the device: {r.error}</span>}
      {d.canReconnectRemote && <span className="mt-1 block text-muted">Repair restarts MeshAgent and, if that does not help, puts it back in place.</span>}
    </>
  );
}

/** An icon per section, from the set the main sidebar uses. A section with none here gets the generic one. */
const SECTION_ICONS: Record<string, LucideIcon> = {
  overview: LayoutDashboard,
  hardware: Cpu,
  software: Package,
  asset: Tag,
  docs: FileText,
  patches: ShieldPlus,
  hardening: ShieldCheck,
  winutil: Wrench,
  firewall: Flame,
  ssh: LockKeyhole,
  logs: Terminal,
  registry: ListTree,
  eventlog: ScrollText,
  ntp: Clock,
  winrm: Workflow,
  laps: KeyRound,
  localpolicy: SlidersHorizontal,
  settings: Settings,
  compliance: ClipboardCheck,
  security: ShieldHalf,
  roles: Server,
  backup: DatabaseBackup,
  hyperv: Boxes,
  history: History,
};

export function DeviceDetailPage() {
  const { id = "" } = useParams();
  const { can, canAt, session } = useAuth();
  const url = useUrlState();
  const device = useApi<Device>(`/devices/${id}`, undefined, { refetchInterval: 30_000 });
  const hasAgent = device.data?.agent != null;
  const inventory = useDeviceInventory(id, hasAgent);
  // The virtual machine this computer is, or a proposal to review (ADR-0099 section 7).
  const guestRows = useGuestRows(id, hasAgent && can("hyperv.view"));
  // The Patches tab shows once EasyPatch is set up (ADR-0030).
  const patching = useApi<PatchStatus>(can("patch.view") ? "/patching" : null, undefined, { staleTime: 60_000 });
  // Windows management modules (ADR-0073): the detected roles decide which module tabs are offered.
  const roles = useApi<DeviceRoles>(hasAgent && device.data?.platform === "windows" ? `/devices/${id}/roles` : null, undefined, { staleTime: 60_000 });
  const complianceOn = useComplianceEnabled(device.data);
  const [running, setRunning] = useState(false);
  const [moving, setMoving] = useState(false);
  const [kindOpen, setKindOpen] = useState(false);
  const showHistory = can("audit.view");
  // Measured again whenever the header's buttons change.
  const shown = device.data;
  const actionsKey = shown
    ? [shown.id, allowedKinds(shown).join(), shown.canRunScripts, canRepair(shown), shown.canRestartAgent, can("device.edit"), shown.canSetKind, shown.canRemove && !shown.removal].join("|")
    : "";
  const { fit, areaRef: headerRow, contentRef: actionsRow } = useFitsInline(actionsKey);
  const compact = fit === "compact";

  if (device.isPending) return <Spinner />;
  if (device.isError) return <ErrorState error={device.error} onRetry={() => void device.refetch()} />;
  const d = device.data;
  const atDevice = (p: Parameters<typeof can>[0]) => canAt(p, { organizationId: d.organizationId, siteId: d.siteId });
  const eventlogLive = d.platform === "windows" && atDevice("eventlog.view");
  const collectedLogs = can("log.view");
  const tabs = [
    { id: "overview", label: "Overview" },
    { id: "hardware", label: "Hardware", hidden: !hasAgent },
    { id: "software", label: "Software", hidden: !hasAgent || !can("software.view") },
    // The asset record (ADR-0066, slice 2): the hardware's identity, warranty and age, for holders of doc.view here.
    { id: "asset", label: "Asset", hidden: !hasAgent || !atDevice("doc.view") },
    // Pages about this device (ADR-0066, slice 1).
    { id: "docs", label: "Documentation", hidden: !hasAgent || !atDevice("doc.view") },
    { id: "patches", label: "Patches", hidden: !hasAgent || patching.data?.configured !== true },
    // Hardening covers Linux (ADR-0051) and Windows (ADR-0054); viewing its findings needs only device.view.
    { id: "hardening", label: "Hardening", hidden: !hasAgent || (d.platform !== "linux" && d.platform !== "windows") },
    // The firewall of a Linux computer (ADR-0090); viewing needs device.view too.
    { id: "firewall", label: "Firewall", hidden: !hasAgent || d.platform !== "linux" },
    // sshd, authorized keys, host keys and key pairs of a Linux computer (ADR-0102); changing needs device.harden.
    { id: "ssh", label: "SSH", hidden: !hasAgent || d.platform !== "linux" || !atDevice("device.view") },
    // Agent logs (ADR-0069) need log.view: Technicians and above.
    { id: "logs", label: "Logs", hidden: !hasAgent || !can("log.view") },
    // The registry editor (ADR-0067): Windows devices with the agent, for holders of registry.view at the device's site.
    { id: "registry", label: "Registry", hidden: !hasAgent || d.platform !== "windows" || !atDevice("registry.view") },
    // The computer's own logs, and the ones the collector gathered (ADR-0068, With ADR-0060: two modes of one tab). Reading
    // a Windows computer's logs live needs eventlog.view at the device's site, the collected ones log.view. The Logs tab
    // above is the agent's own log (ADR-0069), so this one is its own tab.
    { id: "eventlog", label: d.platform === "windows" ? "Event logs" : "Collected logs", hidden: !hasAgent || !(eventlogLive || collectedLogs) },
    // Packet capture (ADR-0110): Linux and Windows computers with the agent, for holders of capture.view or capture.run at the site.
    { id: "capture", label: "Packet capture", hidden: !hasAgent || (d.platform !== "linux" && d.platform !== "windows") || !(atDevice("capture.view") || atDevice("capture.run")) },
    // Time (ADR-0086, amendment 1): the clock, time zone and time service of a Windows or Linux computer with the agent.
    { id: "ntp", label: "Time", hidden: !hasAgent || (d.platform !== "windows" && d.platform !== "linux") || !atDevice("device.view") },
    { id: "winrm", label: "WinRM", hidden: !hasAgent || d.platform !== "windows" || !atDevice("device.view") },
    { id: "firewall", label: "Firewall", hidden: !hasAgent || d.platform !== "windows" || !atDevice("device.view") },
    // The WinUtil items (ADR-0109): Windows computers with the agent; running them needs winutil.run, reading what is known needs device.view.
    { id: "winutil", label: "WinUtil", hidden: !hasAgent || d.platform !== "windows" || !atDevice("device.view") },
    { id: "laps", label: "LAPS", hidden: !hasAgent || d.platform !== "windows" || !atDevice("device.view") },
    // The local policy editor (ADR-0083 section 6): a Windows computer's own policy. A domain controller has the Group Policy view instead.
    { id: "localpolicy", label: "Local policy", hidden: !hasAgent || d.platform !== "windows" || !atDevice("gpo.view") || roles.data?.roles.some((r) => r.module === "group_policy") === true },
    // Agent settings (ADR-0058, slice 3): for devices with the EasyRMM agent, whoever may view the device.
    { id: "settings", label: "Settings", hidden: !hasAgent || !atDevice("device.view") },
    // Compliance (ADR-0078): hidden where the module is off or the viewer may not see its results.
    { id: "compliance", label: "Compliance", hidden: !hasAgent || (d.platform !== "linux" && d.platform !== "windows") || !complianceOn },
    ...DEVICE_MODULE_TABS.map((m) => ({ id: m.id, label: m.label, hidden: moduleTabState(m, roles.data, atDevice) !== "shown" })),
    { id: "history", label: "History", hidden: !hasAgent },
  ];
  // The collected logs used to be a tab of their own; its link opens the same tab in that mode.
  const requested = url.get("tab") === "collected" ? "eventlog" : url.get("tab");
  // A module that is off is not in the strip, but its URL says so instead of falling back to Overview.
  const offModule = DEVICE_MODULE_TABS.find((m) => m.id === requested && moduleTabState(m, roles.data, atDevice) === "off");
  const tab = offModule ? offModule.id : tabs.some((t) => t.id === requested && !t.hidden) ? requested : "overview";
  const showTab = (t: string) => url.set({ tab: t === "overview" ? null : t });
  const kinds = allowedKinds(d);
  const reason = unavailableReason(d);
  const remote = remoteAccessState(d, session?.features.remoteAccess === true);
  // Scripts are offered where the role runs them; the reason shows when the device itself cannot.
  const scriptReason = d.canRunScripts ? cannotRunReason(d) : null;
  const showRuns = can("job.view") && d.agent !== null;
  const showAlerts = can("alert.view");
  const side = hasAgent || showHistory || showRuns || showAlerts;

  return (
    <>
      <PageHeader
        breadcrumb={
          <>
            <Link to="/devices" className="hover:text-fg">
              Devices
            </Link>
            <span className="mx-1.5" aria-hidden>
              /
            </span>
            <Link to={`/sites/${d.siteId}`} className="hover:text-fg">
              {d.organizationName} / {d.siteName}
            </Link>
          </>
        }
        title={d.name}
        subtitle={[d.osDescription || platformName(d.platform), kindText(d)].filter(Boolean).join(" · ")}
        rowRef={headerRow}
        actions={
          // One line while it fits; then the management actions are icons only (useFitsInline).
          <div ref={actionsRow} data-fit={fit} className={cx("flex items-center gap-2", fit === "full" ? "w-max flex-nowrap" : "flex-wrap justify-end")}>
            {kinds.map((k, i) =>
              k === "rdp" ? (
                <RemoteDesktopButton key={k} device={d} primary={i === 0} />
              ) : (
                <SessionButton key={k} device={d} kind={k} primary={i === 0} disabledReason={reason ?? undefined} />
              ),
            )}
            <div className="flex flex-wrap items-center gap-2">
              {d.canRunScripts && (
                <CompactableButton compact={compact} label="Run script" icon={<Play className="size-4" aria-hidden />} onClick={() => setRunning(true)} disabled={scriptReason !== null} title={scriptReason ?? undefined} />
              )}
              <RepairButton device={d} compact={compact} />
              <RestartAgentButton device={d} compact={compact} />
              {can("device.edit") && <CompactableButton compact={compact} label="Move to…" icon={<MoveRight className="size-4" aria-hidden />} onClick={() => setMoving(true)} />}
              {d.canSetKind && <CompactableButton compact={compact} label="Device kind…" icon={<Server className="size-4" aria-hidden />} onClick={() => setKindOpen(true)} />}
              <RemoveDeviceButton device={d} />
            </div>
          </div>
        }
      />

      <ReplacedBanner device={d} />
      <RemovalBanner device={d} />
      <HyperVHoldBadge device={d} roles={roles.data} />
      <MoveDialog devices={[d]} open={moving} onClose={() => setMoving(false)} />
      <DeviceKindDialog device={d} open={kindOpen} onClose={() => setKindOpen(false)} />

      {kinds.length > 0 && reason && (
        <Alert tone="info" className="mb-5" title={reason}>
          {d.online ? <NotConnected device={d} /> : `Last seen ${formatRelative(d.lastSeenAt)}. Remote sessions can start again once the device reconnects; this page checks every 30 seconds.`}
        </Alert>
      )}

      <RepairStatus device={d} />
      <PatchingAgentCard device={d} />
      <AgentTrustCard device={d} terminal={<SessionButton device={d} kind="terminal" primary={false} />} />
      <AgentKeyCard device={d} terminal={<SessionButton device={d} kind="terminal" primary={false} />} />

      {hasAgent && (
        <>
          <SideNav>
            <div className="flex flex-col">
              <div className="flex h-14 shrink-0 flex-col justify-center border-b border-line px-4">
                <div className="truncate text-sm font-semibold" title={d.name}>
                  {d.name}
                </div>
                <div className="mt-0.5 flex items-center gap-1.5 text-xs text-muted">
                  <span role="img" aria-label={d.online ? "Device is online" : "Device is offline"} className={cx("size-2 rounded-full", d.online ? "bg-ok" : "bg-subtle")} />
                  <span aria-hidden>{d.online ? "online" : "offline"}</span>
                </div>
              </div>
              <div className="p-2">
                <VerticalTabs
                  tabs={tabs.map((t) => {
                    const Icon = SECTION_ICONS[t.id] ?? SlidersHorizontal;
                    return { ...t, icon: <Icon className="size-4 shrink-0" aria-hidden /> };
                  })}
                  active={tab}
                  onChange={showTab}
                  label={`${d.name} sections`}
                />
              </div>
            </div>
          </SideNav>
          {/* Below lg the column is not shown; a picker takes its place. */}
          <div className="mb-4 lg:hidden">
            <Select aria-label="Section" value={tab} onChange={(e) => showTab(e.target.value)}>
              {tabs.filter((t) => !t.hidden).map((t) => (
                <option key={t.id} value={t.id}>
                  {t.label}
                </option>
              ))}
            </Select>
          </div>
        </>
      )}

      {/* A server record without an agent holds the reading of its management controller (ADR-0098). */}
      {!hasAgent && <BmcCard deviceId={d.id} />}

      {tab === "hardware" && (
        <div role="tabpanel" aria-labelledby="tab-hardware">
          {inventory.isPending ? (
            <Spinner />
          ) : inventory.isError ? (
            <ErrorState error={inventory.error} onRetry={() => void inventory.refetch()} />
          ) : (
            <HardwarePanel data={inventory.data} device={d} />
          )}
        </div>
      )}

      {tab === "asset" && (
        <div role="tabpanel" aria-labelledby="tab-asset">
          <AssetPanel deviceId={d.id} />
        </div>
      )}

      {tab === "docs" && (
        <div role="tabpanel" aria-labelledby="tab-docs">
          <PagesPanel subject="device" id={d.id} organizationId={d.organizationId} canManage={atDevice("doc.manage")} title="Pages about this device" />
        </div>
      )}

      {tab === "software" && (
        <div role="tabpanel" aria-labelledby="tab-software">
          {inventory.isPending ? (
            <Spinner />
          ) : inventory.isError ? (
            <ErrorState error={inventory.error} onRetry={() => void inventory.refetch()} />
          ) : (
            <>
              <DeviceSoftwarePolicies device={d} />
              <SoftwarePanel device={d} inventory={inventory.data.inventory} />
            </>
          )}
        </div>
      )}

      {tab === "patches" && (
        <div role="tabpanel" aria-labelledby="tab-patches">
          <PatchesPanel device={d} />
        </div>
      )}

      {tab === "hardening" && (
        <div role="tabpanel" aria-labelledby="tab-hardening">
          <PosturePanel deviceId={d.id} />
          <PostureHistory deviceId={d.id} />
          {d.platform === "windows" ? <WindowsHardeningPanel device={d} /> : <HardeningPanel device={d} />}
        </div>
      )}

      {tab === "compliance" && (
        <div role="tabpanel" aria-labelledby="tab-compliance">
          <DeviceCompliance device={d} />
        </div>
      )}

      {tab === "firewall" && d.platform === "linux" && (
        <div role="tabpanel" aria-labelledby="tab-firewall">
          <LinuxFirewallPanel device={d} />
        </div>
      )}

      {tab === "ssh" && d.platform === "linux" && (
        <div role="tabpanel" aria-labelledby="tab-ssh">
          <SshTab device={d} />
        </div>
      )}
      {tab === "logs" && (
        <div role="tabpanel" aria-labelledby="tab-logs">
          <AgentLogsPanel device={d} />
        </div>
      )}

      {tab === "capture" && (
        <div role="tabpanel" aria-labelledby="tab-capture">
          <CapturePanel device={d} />
        </div>
      )}

      {tab === "registry" && (
        <div role="tabpanel" aria-labelledby="tab-registry">
          <RegistryPanel device={d} canEdit={atDevice("registry.edit")} canReveal={atDevice("job.view_sensitive")} canRemoveData={atDevice("registry.edit") && atDevice("job.manage") && atDevice("job.view_sensitive")} />
        </div>
      )}

      {tab === "eventlog" && (
        <div role="tabpanel" aria-labelledby="tab-eventlog">
          <EventLogsTab device={d} live={eventlogLive} collected={collectedLogs} initialMode={url.get("tab") === "collected" || !eventlogLive ? "collected" : "computer"} />
        </div>
      )}

      {tab === "ntp" && (
        <div role="tabpanel" aria-labelledby="tab-ntp">
          {d.platform === "linux" ? <LinuxTimeTab device={d} /> : <NtpTab device={d} />}
        </div>
      )}

      {tab === "settings" && (
        <div role="tabpanel" aria-labelledby="tab-settings">
          <DeviceSettingsTab device={d} />
        </div>
      )}

      {tab === "winrm" && (
        <div role="tabpanel" aria-labelledby="tab-winrm">
          <WinrmTab device={d} />
        </div>
      )}

      {tab === "firewall" && d.platform === "windows" && (
        <div role="tabpanel" aria-labelledby="tab-firewall">
          <DeviceFirewall device={d} />
        </div>
      )}

      {tab === "winutil" && d.platform === "windows" && (
        <div role="tabpanel" aria-labelledby="tab-winutil">
          <DeviceWinUtil device={d} />
        </div>
      )}

      {tab === "localpolicy" && (
        <div role="tabpanel" aria-labelledby="tab-localpolicy">
          <LocalPolicyTab device={d} />
        </div>
      )}

      {tab === "laps" && (
        <div role="tabpanel" aria-labelledby="tab-laps">
          <LapsTab device={d} />
        </div>
      )}

      {offModule && (
        <div role="tabpanel" aria-label={offModule.label}>
          <ModuleOff device={d} label={roles.data?.roles.find((r) => r.module === offModule.module)?.label ?? offModule.label} />
        </div>
      )}

      {DEVICE_MODULE_TABS.map((m) =>
        tab === m.id && !offModule ? (
          <div key={m.id} role="tabpanel" aria-labelledby={`tab-${m.id}`}>
            <m.component device={d} />
          </div>
        ) : null,
      )}

      {tab === "history" && (
        <div role="tabpanel" aria-labelledby="tab-history">
          <InventoryHistoryPanel device={d} />
        </div>
      )}

      {tab === "overview" && (
      <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-3" role={hasAgent ? "tabpanel" : undefined} aria-labelledby={hasAgent ? "tab-overview" : undefined}>
        <div className={side ? "flex min-w-0 flex-col gap-5 xl:col-span-2" : "flex min-w-0 flex-col gap-5 xl:col-span-3"}>
        <Card title="Details">
          <KeyValueList
            items={[
              ["Status", <DeviceStatusBadge key="s" device={d} />],
              ["Last seen", d.replaced ? "Replaced by a newer enrollment" : d.online ? "Now" : <span title={formatDateTime(d.lastSeenAt)}>{formatRelative(d.lastSeenAt)}</span>],
              ["Hostname", d.hostname || "—"],
              ["Operating system", d.osDescription || platformName(d.platform)],
              [
                "Organization",
                <Link key="o" to={`/organizations/${d.organizationId}`} className="text-accent hover:underline">
                  {d.organizationName}
                </Link>,
              ],
              [
                "Site",
                <Link key="si" to={`/sites/${d.siteId}`} className="text-accent hover:underline">
                  {d.siteName}
                </Link>,
              ],
              ["Device group", d.deviceGroupName || <span className="text-muted">None</span>],
              ["EasyRMM agent", <AgentLine key="a" device={d} />],
              ...guestRows,
              [
                "Remote access",
                <span key="r">
                  {remote.label}
                  {remote.hint && <span className="block text-xs text-muted">{remote.hint}</span>}
                </span>,
              ],
              ...(d.agent ? [["Enrolled", formatDateTime(d.agent.enrolledAt)] as [string, string]] : []),
              ["First seen", formatDateTime(d.createdAt)],
            ]}
          />
        </Card>
        {hasAgent && <PerformanceCard deviceId={d.id} />}
        {hasAgent && d.platform === "windows" && <DefenderPanel deviceId={d.id} />}
        </div>
        {side && (
          <div className="flex min-w-0 flex-col gap-5">
            {showAlerts && <DeviceHelpRequests deviceId={d.id} />}
            {showAlerts && <DeviceAlertsCard deviceId={d.id} />}
            {showAlerts && <DeviceSuppressionsCard deviceId={d.id} />}
            {hasAgent && <HealthCard query={inventory} online={d.online} windows={d.platform === "windows"} onShowAll={() => showTab("hardware")} />}
            {showRuns && <ScriptRuns deviceId={d.id} />}
            {showHistory && <SessionHistory deviceId={d.id} />}
          </div>
        )}
      </div>
      )}
      {d.canRunScripts && <RunScriptDialog open={running} onClose={() => setRunning(false)} device={d} />}
    </>
  );
}

/** The device's newest script runs; refreshes quickly while one is still going. */
function ScriptRuns({ deviceId }: { deviceId: string }) {
  const runs = useList<JobRun>("/job-runs", { deviceId }, { refetchInterval: (data) => (data?.items.some((r) => isOpen(r.status)) ? 4_000 : 60_000) });
  const recent = runs.items.slice(0, 8);
  return (
    <Card
      title="Scripts"
      padded={false}
      actions={
        <Link to="/jobs" className="text-xs text-accent hover:underline">
          All jobs
        </Link>
      }
    >
      {runs.isPending ? (
        <Spinner />
      ) : runs.isError ? (
        <ErrorState error={runs.error} onRetry={() => void runs.refetch()} compact />
      ) : recent.length === 0 ? (
        <EmptyState title="No scripts have run here" compact>
          Scripts run on this device are listed here with their results.
        </EmptyState>
      ) : (
        <ul className="divide-y divide-line">
          {recent.map((r) => (
            <li key={r.id}>
              <Link to={`/jobs/${r.jobId}/runs/${r.id}`} className="flex items-center justify-between gap-3 px-4 py-2.5 text-sm hover:bg-hover">
                <span className="min-w-0">
                  <span className="block truncate font-medium">{r.scriptName}</span>
                  <span className="text-xs text-muted" title={formatDateTime(r.createdAt)}>
                    {formatRelative(r.createdAt)}
                    {r.exitCode !== null && r.exitCode !== 0 && <> · exit code {r.exitCode}</>}
                  </span>
                </span>
                <RunStatusBadge status={r.status} cancelRequested={r.cancelRequested} />
              </Link>
            </li>
          ))}
        </ul>
      )}
    </Card>
  );
}

/**
 * Starts a remote session in a browser window of its own; the arrow beside it holds the ways to open it. With
 * `disabledReason` the device cannot take a session now: the button stays, disabled, saying why.
 */
function SessionButton({ device, kind, primary, disabledReason }: { device: Device; kind: RemoteKind; primary: boolean; disabledReason?: string }) {
  const name = REMOTE_KIND_NAMES[kind];
  const { openWindow, items } = useSessionOpeners(device.id, kind);
  return (
    <MenuButton
      variant={primary ? "primary" : "secondary"}
      icon={KIND_ICONS[kind]}
      label={`Open ${name}`}
      onMain={openWindow}
      mainDisabled={disabledReason !== undefined}
      mainTitle={disabledReason}
      items={disabledReason === undefined ? items : []}
    >
      {name}
    </MenuButton>
  );
}

function SessionHistory({ deviceId }: { deviceId: string }) {
  const audit = useList<AuditEntry>("/audit", { deviceId, action: "device.remote_session", limit: 10 }, { refetchInterval: 60_000 });
  return (
    <Card
      title="Remote sessions"
      padded={false}
      actions={
        <Link to="/settings?tab=audit&action=device" className="text-xs text-accent hover:underline">
          Audit log
        </Link>
      }
    >
      {audit.isPending ? (
        <Spinner />
      ) : audit.isError ? (
        <ErrorState error={audit.error} onRetry={() => void audit.refetch()} compact />
      ) : audit.items.length === 0 ? (
        <EmptyState title="No sessions yet" compact>
          Every remote session started on this device is listed here.
        </EmptyState>
      ) : (
        <ul className="divide-y divide-line">
          {audit.items.map((e) => {
            const kind = typeof e.details?.kind === "string" ? (REMOTE_KIND_NAMES[e.details.kind as RemoteKind] ?? e.details.kind) : "Session";
            return (
              <li key={e.id} className="flex items-baseline justify-between gap-3 px-4 py-2.5 text-sm">
                <span className="min-w-0">
                  <span className="block truncate">{e.actorLabel || e.actorType}</span>
                  <span className="text-xs text-muted">
                    {kind}
                    {e.outcome === "denied" && <span className="text-warn"> · denied</span>}
                    {e.outcome === "failure" && <span className="text-danger"> · failed</span>}
                  </span>
                </span>
                <span className="shrink-0 text-xs text-muted" title={formatDateTime(e.occurredAt)}>
                  {formatRelative(e.occurredAt)}
                </span>
              </li>
            );
          })}
        </ul>
      )}
    </Card>
  );
}
