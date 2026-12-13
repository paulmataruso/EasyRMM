import { useEffect } from "react";
import { useUrlState } from "../../../../../lib/urlState";
import type { VmDialogProps } from "../vmRegistry";

/** The Settings menu entry: it has no dialog, it opens the VM's Settings view (`&vm=<id>&view=settings`) and gets out of the way. */
export function OpenSettings({ vm, onClose }: VmDialogProps) {
  const url = useUrlState();
  const open = url.set;
  useEffect(() => {
    open({ vm: vm.id, view: "settings" });
    onClose();
    // It runs once, when the menu entry is chosen.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  return null;
}
