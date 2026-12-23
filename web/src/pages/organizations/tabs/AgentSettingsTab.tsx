import { useAuth } from "../../../auth/AuthContext";
import { AgentSettingsPanel } from "../../agentsettings/AgentSettingsPanel";
import { HelpSettingsCard, SiteHelpSettingsCard } from "../../helpdesk/HelpSettingsCard";
import type { LevelTabProps } from "../levelTabs";
import { TamperProtectionCard } from "./TamperProtectionCard";

/**
 * The "Agent settings" tab of an organization or a site (ADR-0058, slice 3): each key's value here, where it comes
 * from, and an editor with the "Enforce for everything below" switch where the key allows it. An organization's tab
 * also holds the Windows tamper protection (ADR-0116) for its administrators. Get help (ADR-0121) is turned on here too.
 */
export function AgentSettingsTab({ level, id }: LevelTabProps) {
  const { can, canAt } = useAuth();
  if (level === "group") return null;
  const base = level === "organization" ? `/organizations/${id}/agent-settings` : `/sites/${id}/agent-settings`;
  // The server judges the write per scope; this only hides the editor from who can never use it.
  return (
    <div className="flex flex-col gap-4">
      {level === "organization" && canAt("org.manage", { organizationId: id }) && <TamperProtectionCard organizationId={id} />}
      {level === "organization" && canAt("org.manage", { organizationId: id }) && <HelpSettingsCard organizationId={id} />}
      {level === "site" && can("site.manage") && <SiteHelpSettingsCard siteId={id} />}
      <AgentSettingsPanel base={base} scope={level} editable={can("device.configure")} />
    </div>
  );
}
