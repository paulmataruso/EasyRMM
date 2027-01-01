import { Navigate, useSearchParams } from "react-router";
import { PackageSearch } from "lucide-react";
import { useAuth } from "../../auth/AuthContext";
import { UNKNOWN_SCOPE, useNodeScope } from "../../components/ScopeNote";
import { Alert, EmptyState, PageHeader, Spinner, Tabs } from "../../components/ui";
import { useUrlState } from "../../lib/urlState";
import { CatalogTab } from "./CatalogTab";
import { OfficeDeployments } from "./OfficeDeployments";

/** Where the policies went (ADR-0143): the Software tab of the named level, or the list to choose an organization from. */
function policiesPath(params: URLSearchParams): string {
  for (const [key, section] of [["groupId", "groups"], ["siteId", "sites"], ["organizationId", "organizations"]] as const) {
    const id = params.get(key);
    if (id) return `/${section}/${encodeURIComponent(id)}?tab=software`;
  }
  return "/organizations";
}

/**
 * The software catalog and the Office deployments (ADR-0028). The policies that keep packages on devices are on each
 * organization's, site's and device group's Software tab (ADR-0143).
 */
export function SoftwareCatalogPage() {
  const { can } = useAuth();
  const url = useUrlState();
  const [params] = useSearchParams();
  const scope = useNodeScope();
  if (params.get("tab") === "policies") return <Navigate to={policiesPath(params)} replace />;
  if (!can("software.manage")) {
    return (
      <EmptyState title="Software" icon={<PackageSearch className="size-8" aria-hidden />}>
        You need permission to manage software to use the catalog.
      </EmptyState>
    );
  }
  // Old links to the Office source of the catalog land on the Microsoft Office tab.
  if (params.get("source") === "office" && !params.get("tab")) {
    const next = new URLSearchParams(params);
    next.delete("source");
    next.set("tab", "office");
    return <Navigate to={`?${next.toString()}`} replace />;
  }
  const t = url.get("tab");
  const tab = t === "office" ? t : "catalog";
  return (
    <>
      <PageHeader
        title="Software"
        subtitle="Packages your organizations manage. The policies that install, update or remove them are on the Software tab of each organization, site and device group."
      />
      <Tabs
        tabs={[
          { id: "catalog", label: "Catalog" },
          { id: "office", label: "Microsoft Office" },
        ]}
        active={tab}
        onChange={(id) => url.go({ tab: id === "catalog" ? null : id })}
      />
      {scope.status === "unknown" ? (
        <Alert tone="warn">{UNKNOWN_SCOPE}</Alert>
      ) : scope.status === "loading" ? (
        <Spinner />
      ) : tab === "catalog" ? (
        <CatalogTab />
      ) : (
        <>
          <OfficeDeployments />
          <CatalogTab office />
        </>
      )}
    </>
  );
}
