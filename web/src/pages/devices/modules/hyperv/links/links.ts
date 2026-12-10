import { api } from "../../../../../api/client";
import { useApi, useApiMutation } from "../../../../../api/hooks";

// The links between a host's virtual machines and EasyRMM computers (ADR-0099 section 7). The server proposes a link and a
// person decides it; nothing here links by itself.

export interface DeviceRef {
  id: string;
  name: string;
  /** "windows", "linux" and so on: Remote Desktop is offered for Windows computers only. */
  platform?: string;
}

export interface GuestCandidate extends DeviceRef {
  /** What the computer shares with the VM. */
  evidence: ("serial" | "mac")[];
}

export type LinkState = "none" | "proposed" | "linked" | "refused";

export interface GuestLink {
  hostId: string;
  hostName: string;
  organizationId: string;
  siteId: string;
  vmId: string;
  vmName: string;
  /** The VM's power state as the host reported it. */
  state: string;
  linkState: LinkState;
  basis?: string;
  guest: DeviceRef | null;
  candidates: GuestCandidate[];
  decidedAt: string | null;
  seenAt: string;
}

export interface GuestSide {
  linked: GuestLink | null;
  proposed: GuestLink[];
}

export interface FleetPage {
  items: GuestLink[];
  truncated: boolean;
}

export type Decision = "link" | "refuse" | "unlink";

const MINUTE = 60_000;

/** The links of one host's VMs. Off for a person who may not see Hyper-V on the host. */
export function useHostGuests(hostId: string, enabled = true) {
  return useApi<{ items: GuestLink[] }>(enabled ? `/hyperv/hosts/${hostId}/guests` : null, undefined, { refetchInterval: MINUTE });
}

/** The VM a computer is, and the VMs proposed for it; nothing for a person who may not see their host. */
export function useGuestSide(deviceId: string, enabled: boolean) {
  return useApi<GuestSide>(enabled ? `/devices/${deviceId}/hyperv/guest-link` : null, undefined, { refetchInterval: MINUTE });
}

/** The VMs of an organization, or of one of its sites. */
export function useFleet(orgId: string, siteId?: string) {
  return useApi<FleetPage>(`/organizations/${orgId}/hyperv/vms`, siteId ? { siteId } : undefined, { refetchInterval: MINUTE });
}

/** Records a decision. A link asks for the second factor (the client handles that). */
export function useDecide(onDone: () => void) {
  return useApiMutation(
    (v: { hostId: string; vmId: string; decision: Decision; guestDeviceId?: string }) =>
      api.post(`/hyperv/hosts/${v.hostId}/vms/${v.vmId}/guest-link`, { decision: v.decision, ...(v.guestDeviceId ? { guestDeviceId: v.guestDeviceId } : {}) }),
    { invalidate: ["/hyperv", "/devices", "/organizations", "/audit"], onSuccess: onDone },
  );
}

/** "Same serial number", "Same network address" as the sentence for what matched. */
export function evidenceText(e: GuestCandidate["evidence"]): string {
  const parts = [e.includes("serial") ? "same BIOS serial number" : "", e.includes("mac") ? "same network adapter address" : ""].filter(Boolean);
  const text = parts.join(" and ");
  return text ? text.charAt(0).toUpperCase() + text.slice(1) : "No match";
}

/** What the link says in a few words, for a list. */
export function linkLabel(l: Pick<GuestLink, "linkState" | "guest" | "candidates">): string {
  if (l.linkState === "linked" && l.guest) return l.guest.name;
  if (l.linkState === "proposed") return l.candidates.length === 1 ? "Link proposed" : `${l.candidates.length} computers proposed`;
  return "—";
}
