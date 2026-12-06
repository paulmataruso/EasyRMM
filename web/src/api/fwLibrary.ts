// The firewall rule library (ADR-0101): well-known services that the Add forms, the organization templates and the
// inbound policy wizard offer. One list from the server, the same for everyone.
import { useApi } from "./hooks";
import type { List } from "./types";

export type FwPlatform = "linux" | "windows";

/** Who a library rule should allow by default. */
export type FwScope = "any" | "local" | "management";

/** One inbound allow of an entry. The port is a port, a range, or (Windows) a keyword such as RPCEPMap. */
export interface FwLibraryRule {
  protocol: "tcp" | "udp" | "icmp" | "icmpv6";
  port?: string;
  icmpType?: string;
  /** Set when the rule is for one platform only. */
  platform?: FwPlatform;
}

export interface FwLibraryEntry {
  id: string;
  label: string;
  description: string;
  platforms: FwPlatform[];
  rules: FwLibraryRule[];
  /** A composite: the ids of the entries whose rules it stands for. */
  includes?: string[];
  scope: FwScope;
  /** The computer's own port is read instead of the listed one: sshd's ports, or the Remote Desktop port. */
  resolve?: "ssh_ports" | "rdp_port";
  /** The firewalld service and the ufw profile that stand for the entry. */
  firewalld?: string;
  ufw?: string;
  warning?: string;
}

/** The library, or the entries of one platform. */
export function useFwLibrary(platform?: FwPlatform) {
  return useApi<List<FwLibraryEntry>>("/api/v1/firewall/library", platform ? { platform } : undefined, {
    staleTime: Infinity,
  });
}
