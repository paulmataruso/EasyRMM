import { useApi } from "../../../api/hooks";
import type { DeviceGroupDetail, Site } from "../../../api/types";
import { ErrorState, Spinner } from "../../../components/ui";
import { PoliciesTab } from "../../software/PoliciesTab";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Software" tab of an organization, a site or a device group (ADR-0143): what installs on a computer's check-in
 * there, and the policies that install, update or remove catalog packages, with what is inherited from above. The
 * catalog itself and the Office deployments are the Software section's.
 */
export function SoftwareTab({ level, id }: LevelTabProps) {
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  const group = useApi<DeviceGroupDetail>(level === "group" ? `/device-groups/${id}` : null);
  if (level === "organization") return <PoliciesTab scope={{ level, organizationId: id, siteId: null, groupId: null }} />;
  const q = level === "site" ? site : group;
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  const organizationId = (site.data ?? group.data)!.organizationId;
  return <PoliciesTab scope={{ level, organizationId, siteId: group.data?.siteId ?? id, groupId: level === "group" ? id : null }} />;
}
