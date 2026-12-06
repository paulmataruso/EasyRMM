import { Dialog } from "../../Dialog";
import { Button } from "../../ui";
import type { Device } from "../../../api/types";

/** The inbound firewall policy wizard (ADR-0101). Skeleton: the dialog only; the steps follow. */
export function FirewallPolicyWizard({ open, onClose, device }: { open: boolean; onClose: () => void; device: Device }) {
  return (
    <Dialog
      open={open}
      onClose={onClose}
      size="lg"
      title="Firewall policy wizard"
      description={`A sane default inbound policy for ${device.name}.`}
      footer={<Button onClick={onClose}>Close</Button>}
    >
      <p className="text-sm text-muted">The steps are coming.</p>
    </Dialog>
  );
}
