import { useApi } from "../../../api/hooks";
import type { Organization, Site } from "../../../api/types";
import { Spinner } from "../../../components/ui";
import { AttachmentsPanel } from "../../docs/AttachmentsPanel";
import { StorageCard } from "../../docs/StorageCard";
import type { LevelTabProps } from "../levelTabs";

/** The files kept with an organization or a site (ADR-0066, slice 3); at the organization, the storage they use. */
export function FilesTab({ level, id }: LevelTabProps) {
  const org = useApi<Organization>(level === "organization" ? `/organizations/${id}` : null);
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  if (level === "site") {
    if (!site.data) return <Spinner />;
    return <AttachmentsPanel subject="site" id={id} canManage={site.data.canManageDocumentation} title="Files at this site" />;
  }
  if (!org.data) return <Spinner />;
  return (
    <div className="flex flex-col gap-4">
      <AttachmentsPanel subject="organization" id={id} canManage={org.data.canManageDocumentation} title="Files of the organization" />
      <StorageCard organizationId={id} />
    </div>
  );
}
