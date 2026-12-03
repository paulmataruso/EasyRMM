import { Link } from "react-router";
import { useApi } from "../api/hooks";
import type { List, PackageGap } from "../api/types";
import { useAuth } from "../auth/AuthContext";
import { Alert } from "./ui";

/**
 * A warning across the console, for people who manage patching, when the patching engine has no EasyPatch agent package
 * for a platform and architecture that enrolled devices run (ADR-0098). Without it the EasyPatch agent cannot be
 * installed there, and nothing else says why.
 */
export function PackageGapBanner() {
  const { can } = useAuth();
  const allowed = can("patch.manage");
  const q = useApi<List<PackageGap>>(allowed ? "/patching/package-gaps" : null, undefined, { refetchInterval: 120_000, staleTime: 60_000 });
  const gaps = q.data?.items ?? [];
  if (!allowed || gaps.length === 0) return null;
  return (
    <div className="px-4 pt-3 sm:px-6 lg:px-8" data-testid="package-gap-banner">
      <Alert tone="warn" title="Some devices cannot get the EasyPatch agent">
        <ul className="list-disc pl-4">
          {gaps.map((g) => (
            <li key={`${g.platform}/${g.arch}`}>{g.message}</li>
          ))}
        </ul>
        <Link to="/settings?tab=patching&view=packages" className="underline">
          Open the agent packages
        </Link>
      </Alert>
    </div>
  );
}
