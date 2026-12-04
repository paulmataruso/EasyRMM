import { useApi } from "../../../api/hooks";
import type { Site } from "../../../api/types";
import { Spinner } from "../../../components/ui";
import { NetworkPanel } from "../../network/NetworkPanel";
import type { LevelTabProps } from "../levelTabs";

/** The VLANs, subnets and assigned addresses of an organization's sites or of one site (ADR-0066, slice 5). */
export function NetworkTab({ level, id }: LevelTabProps) {
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  if (level === "organization") return <NetworkPanel organizationId={id} />;
  return site.data ? <NetworkPanel organizationId={site.data.organizationId} siteId={id} /> : <Spinner />;
}
