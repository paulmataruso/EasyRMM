import { useNavigate } from "react-router";
import type { ComponentType, ReactNode } from "react";
import { useApi } from "../../api/hooks";
import type { PatchStatus, Permission } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { PageSections } from "../../components/PageSections";
import { useUrlState } from "../../lib/urlState";
import { activeTab, LEVEL_TAB_LIST, visibleTabs as shownTabs, type Level, type LevelContext, type LevelTabDef } from "./levelTabList";
import { ComplianceTab } from "../compliance/ComplianceTab";
import { AgentSettingsTab } from "./tabs/AgentSettingsTab";
import { AlertPoliciesTab } from "./tabs/AlertPoliciesTab";
import { AssetsTab } from "./tabs/AssetsTab";
import { ContactsTab } from "./tabs/ContactsTab";
import { CredentialsTab } from "./tabs/CredentialsTab";
import { CustomFieldsTab } from "./tabs/CustomFieldsTab";
import { DocumentationTab } from "./tabs/DocumentationTab";
import { EncryptionTab } from "./tabs/EncryptionTab";
import { FilesTab } from "./tabs/FilesTab";
import { GroupSettingsTab } from "./tabs/GroupSettingsTab";
import { HardeningTab } from "./tabs/HardeningTab";
import { InstallTab } from "./tabs/InstallTab";
import { LogsTab } from "./tabs/LogsTab";
import { MaintenanceWindowsTab } from "./tabs/MaintenanceWindowsTab";
import { NetworkTab } from "./tabs/NetworkTab";
import { NotificationsTab } from "./tabs/NotificationsTab";
import { PatchingTab } from "./tabs/PatchingTab";
import { PeopleTab } from "./tabs/PeopleTab";
import { RecoveryKeysTab } from "./tabs/RecoveryKeysTab";
import { RemoteAccessTab } from "./tabs/RemoteAccessTab";
import { SecurityTab } from "./tabs/SecurityTab";
import { ServerHardwareTab } from "./tabs/ServerHardwareTab";
import { SoftwareTab } from "./tabs/SoftwareTab";
import { SshKeysTab } from "./tabs/SshKeysTab";
import { TimeTab } from "./tabs/TimeTab";
import { VirtualMachinesTab } from "./tabs/VirtualMachinesTab";
import { WindowsModulesTab } from "./tabs/WindowsModulesTab";

export { activeTab, type Level };

/** What a tab component receives: the selection it shows. Fetch your own data; the hooks share the page's cache. */
export interface LevelTabProps {
  level: Level;
  id: string;
}

export interface LevelTab extends LevelTabDef {
  /** Absent only for Overview, whose content each page passes to LevelTabs as `overview`. */
  component?: ComponentType<LevelTabProps>;
}

/** The component of each tab in levelTabList.ts, by id. */
const COMPONENTS: Record<string, ComponentType<LevelTabProps>> = {
  contacts: ContactsTab,
  assets: AssetsTab,
  documentation: DocumentationTab,
  credentials: CredentialsTab,
  files: FilesTab,
  network: NetworkTab,
  "server-hardware": ServerHardwareTab,
  "virtual-machines": VirtualMachinesTab,
  "custom-fields": CustomFieldsTab,
  people: PeopleTab,
  "remote-access": RemoteAccessTab,
  "ssh-keys": SshKeysTab,
  "alert-policies": AlertPoliciesTab,
  notifications: NotificationsTab,
  "maintenance-windows": MaintenanceWindowsTab,
  logs: LogsTab,
  security: SecurityTab,
  hardening: HardeningTab,
  compliance: ComplianceTab,
  encryption: EncryptionTab,
  "recovery-keys": RecoveryKeysTab,
  patching: PatchingTab,
  software: SoftwareTab,
  "windows-modules": WindowsModulesTab,
  time: TimeTab,
  "agent-settings": AgentSettingsTab,
  settings: GroupSettingsTab,
  install: InstallTab,
};

/** The registry: what levelTabList.ts declares, each tab with its component. */
export const LEVEL_TABS: readonly LevelTab[] = LEVEL_TAB_LIST.map((t) => ({ ...t, component: COMPONENTS[t.id] }));

const LEVEL_NAMES: Record<Level, string> = {
  organization: "Organization",
  site: "Site",
  group: "Device group",
};

/** The tabs shown at a level, in order. */
export function visibleTabs(ctx: LevelContext, tabs: readonly LevelTab[] = LEVEL_TABS): LevelTab[] {
  return shownTabs(ctx, tabs);
}

/** The sections, in the column beside the main sidebar, and the active tab's panel. `overview` is the page's own content. */
export function LevelTabs({
  level,
  id,
  name,
  organizationId,
  siteId,
  overview,
  can: canProp,
}: {
  level: Level;
  id: string;
  /** The organization's or site's name, at the top of its sections. */
  name: string;
  /** The organization the site or group belongs to; an organization page can leave it out. */
  organizationId?: string;
  /** The site a group belongs to. */
  siteId?: string;
  overview: ReactNode;
  /**
   * Whether the viewer holds a permission for this selection. A group page passes its own, because a group's authority
   * to change things (its verbose-logging Settings tab) is the group record's own flag, which no scoped permission
   * carries. Left out, the permission is checked at the page's organization or site.
   */
  can?: (permission: Permission) => boolean;
}) {
  const auth = useAuth();
  // Each tab's permission is checked where the page is, not in any scope.
  const can =
    canProp ??
    ((p: Permission) =>
      auth.canAt(p, {
        organizationId: organizationId ?? id,
        siteId: level === "site" ? id : siteId,
      }));
  const url = useUrlState();
  const navigate = useNavigate();
  // Only levels that offer the Patching tab need to know whether the engine is set up; the group level does not, so it
  // makes no request. The same query the pages use for their Patch all button, so it is one request.
  const patchingRelevant = LEVEL_TAB_LIST.some((t) => t.id === "patching" && t.levels.includes(level));
  const patching = useApi<PatchStatus>(
    patchingRelevant && can("patch.view") ? "/patching" : null,
    undefined,
    { staleTime: 60_000 },
  );
  const shown = visibleTabs({ level, can, patchingConfigured: patching.data?.configured === true });
  // Overview is the first tab at every level, its content passed by the page. The registry carries it at the
  // organization and site (so the tree can walk to it); the group's Overview is supplied here.
  const visible = shown[0]?.id === "overview" ? shown : [LEVEL_TABS[0]!, ...shown];
  const active = activeTab(visible, url.get("tab"));
  const Component = active.component;
  return (
    <>
      {visible.some((t) => t.id !== "overview") && (
        <PageSections
          title={name}
          status={LEVEL_NAMES[level]}
          tabs={visible.map((t) => ({
            id: t.id,
            label: t.label,
            group: t.group,
            icon: <t.icon className="size-4 shrink-0" aria-hidden />,
          }))}
          active={active.id}
          // Another section starts as itself: nothing of the last one's filters or open record stays in the URL.
          onChange={(t) => t !== active.id && navigate({ search: t === "overview" ? "" : `?tab=${t}` })}
          label={`${name} sections`}
        />
      )}
      {Component ? (
        // Keyed by the selection: walking the tree keeps the tab, and nothing of the last one's filters or dialogs with it.
        <div key={`${level}:${id}`} role="tabpanel" aria-labelledby={`tab-${active.id}`}>
          <Component level={level} id={id} />
        </div>
      ) : (
        overview
      )}
    </>
  );
}
