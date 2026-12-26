import { useAuth } from "../../../auth/AuthContext";
import { AccountCards } from "../../devices/modules/hyperv/credentials/Credentials";

/** The saved remote desktop and Hyper-V host accounts of an organization or a site, for people who may open a remote desktop there. */
export function RemoteAccountCards({ level, id, organizationId, name }: { level: "organization" | "site"; id: string; organizationId: string; name: string }) {
  const { canAt } = useAuth();
  if (!canAt("device.remote_desktop", { organizationId, siteId: level === "site" ? id : undefined })) return null;
  return <AccountCards level={level} id={id} name={name} />;
}
