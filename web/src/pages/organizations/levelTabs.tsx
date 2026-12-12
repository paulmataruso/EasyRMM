import type { ComponentType, ReactNode } from "react";
import { useApi } from "../../api/hooks";
import type { PatchStatus, Permission } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { Tabs } from "../../components/ui";
import { useUrlState } from "../../lib/urlState";
import { ComplianceTab } from "../compliance/ComplianceTab";
import { AgentSettingsTab } from "./tabs/AgentSettingsTab";
import { AlertPoliciesTab } from "./tabs/AlertPoliciesTab";
import { AssetsTab } from "./tabs/AssetsTab";
import { ContactsTab } from "./tabs/ContactsTab";
import { CredentialsTab } from "./tabs/CredentialsTab";
import { CustomFieldsTab } from "./tabs/CustomFieldsTab";
import { DocumentationTab } from "./tabs/DocumentationTab";
import { FilesTab } from "./tabs/FilesTab";
import { HardeningTab } from "./tabs/HardeningTab";
import { InstallTab } from "./tabs/InstallTab";
import { LogsTab } from "./tabs/LogsTab";
import { NetworkTab } from "./tabs/NetworkTab";
import { NotificationsTab } from "./tabs/NotificationsTab";
import { PatchingTab } from "./tabs/PatchingTab";
import { PeopleTab } from "./tabs/PeopleTab";
import { EncryptionTab } from "./tabs/EncryptionTab";
import { RecoveryKeysTab } from "./tabs/RecoveryKeysTab";
import { RemoteAccessTab } from "./tabs/RemoteAccessTab";
import { ServerHardwareTab } from "./tabs/ServerHardwareTab";
import { SshKeysTab } from "./tabs/SshKeysTab";
import { TimeTab } from "./tabs/TimeTab";
import { SecurityTab } from "./tabs/SecurityTab";
import { VirtualMachinesTab } from "./tabs/VirtualMachinesTab";
import { WindowsModulesTab } from "./tabs/WindowsModulesTab";

// The tab strip of the organization and site pages (ADR-0072, slice S4). A tab is one line in LEVEL_TABS: its id (the
// `?tab=` value), label, the permission it needs, the levels it appears at and its component. Order in the array is the
// order on screen, the same at every level. A tab that does not apply is hidden, never greyed.

export type Level = "organization" | "site" | "group";

/** What a tab component receives: the selection it shows. Fetch your own data; the hooks share the page's cache. */
export interface LevelTabProps {
  level: Level;
  id: string;
}

/** What decides whether a tab shows for the selection. */
export interface LevelContext {
  level: Level;
  /** Whether the viewer holds the permission at this selection's level (`useAuth().canAt` for the page's organization or site). */
  can: (permission: Permission) => boolean;
  /** The patching engine is set up (ADR-0030). */
  patchingConfigured: boolean;
}

export interface LevelTab {
  id: string;
  label: string;
  /** The permission checked at the selection's level; null for a tab everyone who can open the page sees. */
  permission: Permission | null;
  levels: readonly Level[];
  /** Extra condition beyond the permission. */
  when?: (ctx: LevelContext) => boolean;
  /** Absent only for Overview, whose content each page passes to LevelTabs as `overview`. */
  component?: ComponentType<LevelTabProps>;
}

/** The registry. S5 to S8 each add one line here and one file under ./tabs. */
export const LEVEL_TABS: readonly LevelTab[] = [
  {
    id: "overview",
    label: "Overview",
    permission: null,
    levels: ["organization", "site"],
  },
  {
    id: "contacts",
    label: "Contacts",
    permission: "doc.view",
    levels: ["organization"],
    component: ContactsTab,
  },
  {
    // The asset record (ADR-0066, slice 2): hardware with its warranty and age, at every level.
    id: "assets",
    label: "Assets",
    permission: "doc.view",
    levels: ["organization", "site", "group"],
    component: AssetsTab,
  },
  {
    // Pages, with search, for the customer's documentation (ADR-0066, slice 1).
    id: "documentation",
    label: "Documentation",
    permission: "doc.view",
    levels: ["organization", "site"],
    component: DocumentationTab,
  },
  {
    // Logins, licence keys and Wi-Fi keys, sealed in the keystore (ADR-0066, slice 7).
    id: "credentials",
    label: "Credentials",
    permission: "doc.view",
    levels: ["organization", "site"],
    component: CredentialsTab,
  },
  {
    // Contracts, diagrams and photos kept with the customer (ADR-0066, slice 3).
    id: "files",
    label: "Files",
    permission: "doc.view",
    levels: ["organization", "site"],
    component: FilesTab,
  },
  {
    // VLANs, subnets, addresses and internet connections (ADR-0066, slice 5).
    id: "network",
    label: "Network",
    permission: "doc.view",
    levels: ["organization", "site"],
    component: NetworkTab,
  },
  {
    // The site's BMC reader and its management controllers, read over Redfish (ADR-0098).
    id: "server-hardware",
    label: "Server hardware",
    permission: "site.view",
    levels: ["site"],
    component: ServerHardwareTab,
  },
  {
    // The virtual machines of the Hyper-V hosts and the EasyRMM computer each one is (ADR-0099 section 7).
    id: "virtual-machines",
    label: "Virtual machines",
    permission: "hyperv.view",
    levels: ["organization", "site"],
    component: VirtualMachinesTab,
  },
  {
    // Fields an organization adds to its records, and the shared ones (ADR-0066, slice 6).
    id: "custom-fields",
    label: "Custom fields",
    permission: "doc.view",
    levels: ["organization"],
    component: CustomFieldsTab,
  },
  {
    id: "people",
    label: "People",
    permission: "user.view",
    levels: ["organization"],
    component: PeopleTab,
  },
  {
    id: "alert-policies",
    label: "Alert policies",
    permission: "monitoring.view",
    levels: ["organization", "site"],
    component: AlertPoliciesTab,
  },
  {
    id: "patching",
    label: "Patching",
    permission: "patch.configure",
    levels: ["organization", "site"],
    when: (ctx) => ctx.patchingConfigured,
    component: PatchingTab,
  },
  {
    id: "security",
    label: "Security",
    permission: "defender.view",
    levels: ["organization", "site"],
    component: SecurityTab,
  },
  {
    id: "windows-modules",
    label: "Windows modules",
    permission: "org.view",
    levels: ["organization", "site"],
    component: WindowsModulesTab,
  },
  {
    id: "recovery-keys",
    label: "Recovery keys",
    permission: "org.manage",
    levels: ["organization"],
    component: RecoveryKeysTab,
  },
  {
    // Every encrypted volume with its state, method, escrow and rotation, and its history (ADR-0081, 2026-12-12).
    id: "encryption",
    label: "Encryption",
    permission: "device.view",
    levels: ["organization", "site", "group"],
    component: EncryptionTab,
  },
  {
    // The accounts that sign in to consoles and remote desktop, kept at this level, and at the organization the switch for the
    // shared ones (ADR-0079, slice 4).
    id: "remote-access",
    label: "Remote access",
    permission: "device.remote_desktop",
    levels: ["organization", "site", "group"],
    component: RemoteAccessTab,
  },
  {
    // The organization's SSH key library (ADR-0102). Shown to whoever may view devices; the tab says "no access" to
    // those who may not harden.
    id: "ssh-keys",
    label: "SSH keys",
    permission: "device.view",
    levels: ["organization"],
    component: SshKeysTab,
  },
  {
    id: "hardening",
    label: "Hardening",
    permission: "device.view",
    levels: ["organization", "site", "group"],
    component: HardeningTab,
  },
  {
    // Time (ADR-0086, amendment 1): the NTP and time zone policy, each computer's time against it, and the clock alerts.
    id: "time",
    label: "Time",
    permission: "device.view",
    levels: ["organization", "site", "group"],
    component: TimeTab,
  },
  {
    // Compliance (ADR-0078): the results, the fix queue and the module's switch. It is shown to those who may view it.
    id: "compliance",
    label: "Compliance",
    permission: "compliance.view",
    levels: ["organization"],
    component: ComplianceTab,
  },
  {
    // Notification channels, their tests and the delivery log (ADR-0053): an organization's administrators.
    id: "notifications",
    label: "Notifications",
    permission: "notification.manage",
    levels: ["organization"],
    component: NotificationsTab,
  },
  {
    // Agent settings (ADR-0058, slice 3): the heartbeat interval and its kin, set here for everything below.
    id: "agent-settings",
    label: "Agent settings",
    permission: "device.view",
    levels: ["organization", "site"],
    component: AgentSettingsTab,
  },
  {
    // Log retention as the platform set it, and the organization's own syslog destinations (ADR-0060).
    id: "logs",
    label: "Logs",
    permission: "org.manage",
    levels: ["organization"],
    component: LogsTab,
  },
  {
    id: "install",
    label: "Install",
    permission: "enrollment.manage",
    levels: ["organization", "site"],
    component: InstallTab,
  },
];

/** The tabs shown at a level, in order. */
export function visibleTabs(
  ctx: LevelContext,
  tabs: readonly LevelTab[] = LEVEL_TABS,
): LevelTab[] {
  return tabs.filter(
    (t) =>
      t.levels.includes(ctx.level) &&
      (t.permission === null || ctx.can(t.permission)) &&
      (t.when?.(ctx) ?? true),
  );
}

/** Tab ids that were renamed: the old `?tab=` still opens the tab. */
const TAB_ALIASES: Record<string, string> = { "patch-policy": "patching" };

/** The active tab: `?tab=` when it is shown at this level, otherwise Overview. */
export function activeTab(
  visible: readonly LevelTab[],
  param: string | null,
): LevelTab {
  const wanted = param === null ? null : (TAB_ALIASES[param] ?? param);
  return visible.find((t) => t.id === wanted) ?? visible[0]!;
}

/** The strip and the active tab's panel. `overview` is the page's own content. */
export function LevelTabs({
  level,
  id,
  organizationId,
  overview,
}: {
  level: Level;
  id: string;
  /** The organization the site or group belongs to; an organization page can leave it out. */
  organizationId?: string;
  overview: ReactNode;
}) {
  const auth = useAuth();
  // Each tab's permission is checked where the page is, not in any scope.
  const can = (p: Permission) =>
    auth.canAt(p, {
      organizationId: organizationId ?? id,
      siteId: level === "site" ? id : undefined,
    });
  const url = useUrlState();
  // The same query the pages use for their Patch all button, so it is one request.
  const patching = useApi<PatchStatus>(
    can("patch.view") ? "/patching" : null,
    undefined,
    { staleTime: 60_000 },
  );
  const visible = visibleTabs({
    level,
    can,
    patchingConfigured: patching.data?.configured === true,
  });
  const active = activeTab(visible, url.get("tab"));
  const Component = active.component;
  return (
    <>
      {visible.some((t) => t.id !== "overview") && (
        <Tabs
          tabs={visible.map((t) => ({ id: t.id, label: t.label }))}
          active={active.id}
          onChange={(t) =>
            url.set({ tab: t === "overview" ? null : t, after: null })
          }
        />
      )}
      {Component ? (
        <div role="tabpanel" aria-labelledby={`tab-${active.id}`}>
          <Component level={level} id={id} />
        </div>
      ) : (
        overview
      )}
    </>
  );
}
