import { Link } from "react-router";
import { PauseCircle } from "lucide-react";
import { useApi } from "../../../../../api/hooks";
import type { Device, DeviceRoles } from "../../../../../api/types";
import { useAuth } from "../../../../../auth/AuthContext";
import { Badge } from "../../../../../components/ui";
import { opsPath } from "./OperationDialogs";
import type { HvOperation } from "./operations";

/**
 * The device header's hold badge (ADR-0099 section 14): while a Hyper-V operation holds a computer, its restarts, shutdowns,
 * installs and updates wait. Shown only to someone who may see the Hyper-V tab, on a computer that has the role, and only
 * while a hold is live; it links to the operations.
 */
export function HyperVHoldBadge({ device, roles }: { device: Device; roles: DeviceRoles | undefined }) {
  const { canAt } = useAuth();
  const at = { organizationId: device.organizationId, siteId: device.siteId };
  const applies = device.platform === "windows" && canAt("hyperv.view", at) && roles?.roles.some((r) => r.module === "hyperv") === true;
  const read = useApi<{ items: HvOperation[] }>(applies ? opsPath(device.id) : null, undefined, { refetchInterval: 30_000, staleTime: 15_000 });
  const held = (read.data?.items ?? []).filter((o) => o.open && o.hold);
  if (!applies || held.length === 0) return null;
  const first = held[0]!;
  return (
    <div className="mb-3 flex flex-wrap items-center gap-2 text-sm" role="status">
      <Badge tone="warn">
        <PauseCircle className="mr-1 inline size-3.5" aria-hidden />
        Restarts held
      </Badge>
      <span className="text-muted">
        A Hyper-V operation{first.vmName ? ` on ${first.vmName}` : ""} is open, so restarts, shutdowns and installs of this computer wait.
      </span>
      <Link to={{ search: "?tab=hyperv&section=tasks" }} className="text-accent hover:underline">
        See the operation
      </Link>
    </div>
  );
}
