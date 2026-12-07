import { useState, type ReactNode } from "react";
import { Link } from "react-router";
import { useAuth } from "../../../../../auth/AuthContext";
import { Button } from "../../../../../components/ui";
import { GuestLinkDialog } from "./GuestLinkDialog";
import { useGuestSide, type GuestLink } from "./links";

/** Where the VM is shown on its host's page. */
export function vmPath(l: Pick<GuestLink, "hostId" | "vmId">): string {
  return `/devices/${l.hostId}?tab=hyperv&section=machines&vm=${l.vmId}`;
}

function Proposal({ link }: { link: GuestLink }) {
  const [open, setOpen] = useState(false);
  const { canAt } = useAuth();
  const manage = canAt("hyperv.manage", { organizationId: link.organizationId, siteId: link.siteId });
  return (
    <span className="flex flex-wrap items-center gap-2">
      <span>
        Perhaps the virtual machine “{link.vmName}” on{" "}
        <Link to={vmPath(link)} className="text-accent hover:underline">{link.hostName}</Link>
      </span>
      {manage && <Button size="sm" onClick={() => setOpen(true)}>Review</Button>}
      {open && <GuestLinkDialog target={{ hostId: link.hostId, hostName: link.hostName, vmId: link.vmId, vmName: link.vmName }} onClose={() => setOpen(false)} />}
    </span>
  );
}

/**
 * The rows of a computer's Overview about Hyper-V (ADR-0099 section 7): the virtual machine it is, or a proposal to review.
 * Nothing shows for a person who may not see the host, and nothing for a computer no host has reported.
 */
export function useGuestRows(deviceId: string, enabled: boolean): [ReactNode, ReactNode][] {
  const side = useGuestSide(deviceId, enabled);
  const rows: [ReactNode, ReactNode][] = [];
  const linked = side.data?.linked;
  if (linked) {
    rows.push([
      "Virtual machine",
      <span key="vm">
        Virtual machine “{linked.vmName}” on <Link to={vmPath(linked)} className="text-accent hover:underline">{linked.hostName}</Link>
      </span>,
    ]);
  }
  for (const p of side.data?.proposed ?? []) rows.push(["Virtual machine?", <Proposal key={p.hostId + p.vmId} link={p} />]);
  return rows;
}
