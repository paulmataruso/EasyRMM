import { useEffect, useState } from "react";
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
  // A page an asset's list (or a link) names in the address opens at once.
  const fromUrl = useUrlState().get("page");
  const [open, setOpen] = useState<{ id: string; n: number } | null>(fromUrl ? { id: fromUrl, n: 0 } : null);
  // A search on this very tab names another page.
  useEffect(() => {
    if (fromUrl) setOpen((x) => (x?.id === fromUrl ? x : { id: fromUrl, n: (x?.n ?? 0) + 1 }));
  }, [fromUrl]);
  const o = org.data;
  const s = site.data;
  if (!o && !s) return <Spinner />;
  const organizationId = (o?.id ?? s?.organizationId) as string;
  return (
    <div className="flex flex-col gap-4">
      <DocSearch organizationId={level === "organization" ? id : undefined} siteId={level === "site" ? id : undefined} onOpenPage={(pid) => setOpen((x) => ({ id: pid, n: (x?.n ?? 0) + 1 }))} />
      <PagesPanel
        key={open ? `${open.id}-${open.n}` : "list"}
        subject={level === "site" ? "site" : "organization"}
        id={id}
        organizationId={organizationId}
        canManage={(o?.canManageDocumentation ?? s?.canManageDocumentation) === true}
        canAdminister={level === "organization" && o?.canManage === true}
        openId={open?.id ?? null}
        title={level === "site" ? "Pages of this site" : "Pages of the organization"}
      />
    </div>
  );
}
