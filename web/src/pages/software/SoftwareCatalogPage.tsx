import { Navigate, useSearchParams } from "react-router";
import { PackageSearch } from "lucide-react";
import { useAuth } from "../../auth/AuthContext";
import { EmptyState, PageHeader, Tabs } from "../../components/ui";
import { useUrlState } from "../../lib/urlState";
import { CatalogTab } from "./CatalogTab";
import { OfficeDeployments } from "./OfficeDeployments";
import { PoliciesTab } from "./PoliciesTab";

/** The software catalog and the policies that keep it on devices (ADR-0028). */
export function SoftwareCatalogPage() {
  const { can } = useAuth();
  const url = useUrlState();
  const [params] = useSearchParams();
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
  const tab = t === "policies" || t === "office" ? t : "catalog";
  return (
    <>
      <PageHeader
        title="Software"
        subtitle="Packages your organizations manage, and the rules that install, update or remove them on devices."
      />
      <Tabs
        tabs={[
          { id: "catalog", label: "Catalog" },
          { id: "office", label: "Microsoft Office" },
          { id: "policies", label: "Policies" },
        ]}
        active={tab}
        onChange={(id) => url.set({ tab: id === "catalog" ? null : id })}
      />
      {tab === "catalog" ? (
        <CatalogTab />
      ) : tab === "office" ? (
        <>
          <OfficeDeployments organizationId={url.get("organizationId")} />
          <CatalogTab office />
        </>
      ) : (
        <PoliciesTab />
      )}
    </>
  );
}
