import { useApi } from "../../../api/hooks";
import type { DeviceGroupDetail, Organization, Site } from "../../../api/types";
import { ErrorState, Spinner } from "../../../components/ui";
import { AdAccountCard } from "../../docs/AdAccountCard";
import { CredentialKeys } from "../../docs/CredentialKeys";
import { CredentialsPanel } from "../../docs/CredentialsPanel";
import { ReferencesPanel } from "../../docs/ReferencesPanel";
import { AccountCards } from "../../devices/modules/hyperv/credentials/Credentials";
import { RemoteAccountCards } from "./RemoteAccountCards";
import type { LevelTabProps } from "../levelTabs";

/**
 * The credentials stored for an organization or a site (ADR-0066, slice 7). A device group holds only the saved accounts
 * that sign in to remote desktop and Hyper-V hosts (ADR-0143).
 */
export function CredentialsTab({ level, id }: LevelTabProps) {
  const org = useApi<Organization>(level === "organization" ? `/organizations/${id}` : null);
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  const group = useApi<DeviceGroupDetail>(level === "group" ? `/device-groups/${id}` : null);
  if (level === "group") {
    if (group.isError) return <ErrorState error={group.error} onRetry={() => void group.refetch()} />;
    if (!group.data) return <Spinner />;
    return (
      <div className="flex flex-col gap-4">
        <AccountCards level="group" id={id} name={group.data.name} />
      </div>
    );
  }
  const o = org.data;
  const s = site.data;
  if (!o && !s) return <Spinner />;
  return (
    <div className="flex flex-col gap-4">
      <AdAccountCard subject={level === "site" ? "site" : "organization"} id={id} organizationId={(o?.id ?? s?.organizationId) as string} />
      <CredentialsPanel
        subject={level === "site" ? "site" : "organization"}
        id={id}
        organizationId={(o?.id ?? s?.organizationId) as string}
        canManage={(o?.canManageDocumentation ?? s?.canManageDocumentation) === true}
      />
      <ReferencesPanel
        subject={level === "site" ? "site" : "organization"}
        id={id}
        organizationId={(o?.id ?? s?.organizationId) as string}
        canManage={(o?.canManageDocumentation ?? s?.canManageDocumentation) === true}
      />
      <RemoteAccountCards level={level === "site" ? "site" : "organization"} id={id} organizationId={(o?.id ?? s?.organizationId) as string} name={(o?.name ?? s?.name) as string} />
      {o?.canManage === true && <CredentialKeys organizationId={o.id} />}
    </div>
  );
}
