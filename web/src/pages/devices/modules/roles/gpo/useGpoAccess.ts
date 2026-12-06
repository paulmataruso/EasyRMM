import { useApi } from "../../../../../api/hooks";
import type { Device } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import type { AdDomains } from "../../directory/types";

/**
 * What the signed-in person may do with Group Policy on a controller, and whether this controller is the one the domain's changes go through
 * (`other` is the one that is, when it is another). The GPO list and the editor, in the page or in a window of its own, ask the same.
 */
export function useGpoAccess(device: Device) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const perms = { manage: canAt("gpo.manage", at), link: canAt("gpo.link", at), edit: canAt("gpo.edit", at) };
  const domains = useApi<AdDomains>(canAt("ad.view", at) ? `/organizations/${device.organizationId}/ad/domains` : null, undefined, { staleTime: 30_000 });
  const mine = domains.data?.domains.find((d) => d.controllers.some((c) => c.deviceId === device.id));
  const chosen = mine?.controllers.find((c) => c.deviceId === mine.chosen);
  const other = chosen && chosen.deviceId !== device.id ? chosen : null;
  return { perms, other, writable: !other };
}
