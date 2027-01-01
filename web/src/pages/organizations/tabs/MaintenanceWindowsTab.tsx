import { useApi } from "../../../api/hooks";
import type { Site } from "../../../api/types";
import { ErrorState, Spinner } from "../../../components/ui";
import { WindowsPanel } from "../../notifications/WindowsPanel";
import type { LevelTabProps } from "../levelTabs";

/**
 * The "Maintenance windows" tab (ADR-0053, ADR-0143): at an organization every site's windows, at a site that site's
 * own. A window belongs to a site.
 */
export function MaintenanceWindowsTab({ level, id }: LevelTabProps) {
  if (level === "site") return <SiteWindows id={id} />;
  return <WindowsPanel organizationId={id} />;
}

function SiteWindows({ id }: { id: string }) {
  const site = useApi<Site>(`/sites/${id}`);
  if (site.isPending) return <Spinner />;
  if (site.isError) return <ErrorState error={site.error} onRetry={() => void site.refetch()} />;
  return <WindowsPanel organizationId={site.data.organizationId} siteId={id} />;
}
