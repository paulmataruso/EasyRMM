import { MoreHorizontal, MoveRight, Play, Server } from "lucide-react";
import type { ReactNode } from "react";
import type { Device } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { MenuButton } from "../../components/Menu";
import { Button, CompactableButton } from "../../components/ui";
import type { Fit } from "../../lib/useFitsInline";
import { useDomainTrustAction } from "./modules/directory/computers/domainTrust";
import { cannotRunReason } from "../scripts/scriptText";
import { useRemoveAction } from "./deviceRemoval";
import { useRepairAction } from "./remoteRepair";
import { useRestartAction } from "./restartAgent";

/** One thing to do with a device, shown as a button or as an item of the "More actions" menu. */
export interface DeviceAction {
  id: string;
  label: string;
  icon: ReactNode;
  onSelect: () => void;
  disabledReason?: string;
}

/**
 * The device header's management actions and Remove, in the form the header has room for (useFitsInline): labelled
 * buttons; icons with Remove labelled; one "More actions" menu beside Remove; or that menu with Remove in it. The
 * dialogs of Repair, Restart agent and Remove are held here, outside the form shown, so that resizing the window does
 * not close them.
 */
export function DeviceActions({ device: d, fit, onRunScript, onMove, onKind }: {
  device: Device;
  fit: Fit;
  onRunScript: () => void;
  onMove: () => void;
  onKind: () => void;
}) {
  const { can } = useAuth();
  const repair = useRepairAction(d);
  const restart = useRestartAction(d);
  const trust = useDomainTrustAction(d);
  const remove = useRemoveAction(d);
  const actions: DeviceAction[] = [
    // Scripts are offered where the role runs them; the reason shows when the device itself cannot.
    d.canRunScripts ? { id: "run", label: "Run script", icon: <Play className="size-4" aria-hidden />, onSelect: onRunScript, disabledReason: cannotRunReason(d) ?? undefined } : null,
    repair.action,
    restart.action,
    trust.action,
    can("device.edit") ? { id: "move", label: "Move to…", icon: <MoveRight className="size-4" aria-hidden />, onSelect: onMove } : null,
    d.canSetKind ? { id: "kind", label: "Device kind…", icon: <Server className="size-4" aria-hidden />, onSelect: onKind } : null,
  ].filter((a) => a !== null);
  const inMenu = fit === "menu" || fit === "menuAll" || fit === "icons";
  const removeInMenu = fit === "menuAll" || fit === "icons";
  const items = [
    ...(inMenu ? actions : []),
    ...(removeInMenu && remove.action ? [{ ...remove.action, danger: true, separated: actions.length > 0 }] : []),
  ];
  return (
    <>
      {!inMenu &&
        actions.map((a) => (
          <CompactableButton key={a.id} compact={fit === "compact"} label={a.label} icon={a.icon} onClick={a.onSelect} disabled={a.disabledReason !== undefined} title={a.disabledReason} />
        ))}
      {items.length > 0 && <MenuButton label="More actions" iconOnly icon={<MoreHorizontal className="size-4" aria-hidden />} items={items} />}
      {!removeInMenu && remove.action && (
        <Button variant="danger" icon={remove.action.icon} onClick={remove.action.onSelect}>
          {remove.action.label}
        </Button>
      )}
      {repair.dialog}
      {restart.dialog}
      {trust.dialog}
      {remove.dialog}
    </>
  );
}
