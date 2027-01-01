import type { ReactNode } from "react";
import { useApi, useList, useOrganizations, useSites } from "../api/hooks";
import type { Device, DeviceGroup } from "../api/types";
import { useUrlState } from "../lib/urlState";

/** The node of the tree a section's list is narrowed to (ADR-0143), with the names its notes use. */
export interface NodeScope {
  level: "all" | "organization" | "site" | "group" | "device";
  organizationId: string;
  siteId: string;
  groupId: string;
  deviceId: string;
  organizationName: string;
  siteName: string;
  groupName: string;
  deviceName: string;
  /**
   * "loading" while the organization or site of the chosen node is still being read, "unknown" when it cannot be: a
   * page must not list anything then, because an unfiltered list would be wider than what was chosen.
   */
  status: "ok" | "loading" | "unknown";
}

export function useNodeScope(): NodeScope {
  const url = useUrlState();
  const deviceId = url.get("deviceId");
  const orgs = useOrganizations();
  const sites = useSites();
  const device = useApi<Device>(deviceId ? `/devices/${encodeURIComponent(deviceId)}` : null, undefined, { staleTime: 30_000 });
  const groupParam = url.get("groupId") || device.data?.deviceGroupId || "";
  const siteId = url.get("siteId") || device.data?.siteId || "";
  const site = sites.items.find((s) => s.id === siteId);
  const organizationId = url.get("organizationId") || device.data?.organizationId || site?.organizationId || "";
  const groups = useList<DeviceGroup>(groupParam && siteId ? `/sites/${siteId}/device-groups` : null, undefined, { staleTime: 30_000 });
  const level = deviceId ? "device" : url.get("groupId") ? "group" : url.get("siteId") ? "site" : url.get("organizationId") ? "organization" : "all";

  const missing = level !== "all" && (!organizationId || (level !== "organization" && !siteId));
  const reading = (deviceId !== "" && device.isPending) || (siteId !== "" && sites.isPending);
  return {
    level,
    organizationId,
    siteId,
    groupId: groupParam,
    deviceId,
    organizationName: orgs.items.find((o) => o.id === organizationId)?.name ?? "the organization",
    siteName: site?.name ?? "the site",
    groupName: groups.items.find((g) => g.id === groupParam)?.name ?? "the group",
    deviceName: device.data?.name ?? "this computer",
    status: !missing ? "ok" : reading ? "loading" : "unknown",
  };
}

/** The one line that says what a list shows (ADR-0143 rule 9). */
export function ScopeNote({ children }: { children: ReactNode }) {
  return (
    <p className="mb-3 text-sm text-muted" data-testid="scope-note">
      {children}
    </p>
  );
}

/** What is shown when the chosen node cannot be read: nothing, rather than a wider list. */
export const UNKNOWN_SCOPE = "The site or computer in the address could not be read. Choose one in the tree.";
