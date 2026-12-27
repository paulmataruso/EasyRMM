import { useMemo } from "react";
import { Link } from "react-router";
import { useDeviceAlertCounts } from "../api/hooks";
import type { DeviceAlertCount } from "../api/types";
import { useAuth } from "../auth/AuthContext";
import { plural } from "../lib/format";
import { cx } from "./ui";

/** The shape of an alert count, the same in the menu's alerts tree and beside a device's name. */
export const alertPillClass = "min-w-5 shrink-0 rounded-full px-1.5 text-center text-xs leading-5 font-semibold tabular-nums";

export const alertCountText = (n: number) => (n > 99 ? "99+" : n.toLocaleString());

/** An alert count in words: "3 active alerts, 1 critical". */
export function alertCountLabel(active: number, critical: number): string {
  return `${plural(active, "active alert")}${critical > 0 ? `, ${critical.toLocaleString()} critical` : ""}`;
}

/** The active alerts of every device that has any, by device, for those who may see alerts: one request for a whole list. */
export function useAlertCountsByDevice(): ReadonlyMap<string, DeviceAlertCount> {
  const { can } = useAuth();
  const counts = useDeviceAlertCounts(can("alert.view"));
  return useMemo(() => new Map(counts.items.map((c) => [c.deviceId, c])), [counts.items]);
}

/** A device's active alerts beside its name, linking to them; nothing while it has none. */
export function AlertBubble({ count }: { count: DeviceAlertCount | undefined }) {
  if (!count || count.active === 0) return null;
  const label = alertCountLabel(count.active, count.critical);
  return (
    <Link
      to={`/alerts?deviceId=${encodeURIComponent(count.deviceId)}`}
      aria-label={label}
      title={label}
      onClick={(e) => e.stopPropagation()}
      className={cx(
        alertPillClass,
        "ml-1.5 inline-block hover:underline",
        count.critical > 0 ? "bg-danger text-white" : "bg-warn-soft text-warn",
      )}
    >
      {alertCountText(count.active)}
    </Link>
  );
}
