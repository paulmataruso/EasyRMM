import { useApi } from "../../../api/hooks";
import { useUrlState } from "../../../lib/urlState";
import type { Organization, Site } from "../../../api/types";
import { Spinner } from "../../../components/ui";
import { DocSearch } from "../../docs/DocSearch";
import { PagesPanel } from "../../docs/PagesPanel";
import type { LevelTabProps } from "../levelTabs";

/** Search, and the pages kept for an organization or a site (ADR-0066, slice 1). */
export function DocumentationTab({ level, id }: LevelTabProps) {
  const org = useApi<Organization>(level === "organization" ? `/organizations/${id}` : null);
  const site = useApi<Site>(level === "site" ? `/sites/${id}` : null);
  const url = useUrlState();
  const o = org.data;
  const s = site.data;
  if (!o && !s) return <Spinner />;
  const organizationId = (o?.id ?? s?.organizationId) as string;
  return (
    <div className="flex flex-col gap-4">
      <DocSearch organizationId={level === "organization" ? id : undefined} siteId={level === "site" ? id : undefined} onOpenPage={(pid) => url.go({ page: pid, edit: null })} />
      <PagesPanel
        subject={level === "site" ? "site" : "organization"}
        id={id}
        organizationId={organizationId}
        canManage={(o?.canManageDocumentation ?? s?.canManageDocumentation) === true}
        canAdminister={level === "organization" && o?.canManage === true}
        title={level === "site" ? "Pages of this site" : "Pages of the organization"}
      />
    </div>
  );
}
