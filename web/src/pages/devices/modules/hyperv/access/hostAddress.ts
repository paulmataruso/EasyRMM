import type { ConsoleInfoResult } from "./contract.gen";

/** One address of the Hyper-V host, as the dialog offers it for the `.rdp` file. */
export interface HostAddressChoice {
  address: string;
  /** The adapter it is on, as Windows names it. */
  adapter: string;
  /** Another computer on the network cannot reach this one: it is on an internal or NAT virtual switch. */
  internal: boolean;
  /** It is on the adapter that holds the host's default route. */
  isDefault: boolean;
}

const isIPv6 = (a: string) => a.includes(":");

/**
 * The host's addresses for the file, best first. An address on the adapter with the default route comes first (that is the
 * host's management address); then addresses of physical adapters and external switches; the addresses of internal and NAT
 * switches come last, since an operator's own computer cannot reach them. IPv4 comes before IPv6 within a group. An older
 * agent that sends no adapter facts gets its list in the order it sent it.
 */
export function hostAddressChoices(info: Pick<ConsoleInfoResult, "addresses" | "addressNames" | "addressKinds" | "defaultAddresses"> | null | undefined): HostAddressChoice[] {
  if (!info) return [];
  const defaults = new Set(info.defaultAddresses ?? []);
  const all = info.addresses.map((address, i) => ({
    address,
    adapter: info.addressNames?.[i] ?? "",
    internal: info.addressKinds?.[i] === "internal_switch",
    isDefault: defaults.has(address),
    order: i,
  }));
  const rank = (c: (typeof all)[number]) => (c.internal ? 3 : 0) + (c.isDefault ? 0 : 1) + (isIPv6(c.address) ? 0.5 : 0);
  return all.sort((a, b) => rank(a) - rank(b) || a.order - b.order).map(({ order: _order, ...c }) => c);
}

/** The text shown for one choice in the list. */
export function hostAddressLabel(c: HostAddressChoice): string {
  const note = c.isDefault ? "the host's main address" : c.internal ? "a virtual switch other computers cannot reach" : "";
  const parts = [c.adapter, note].filter((p) => p !== "");
  return parts.length === 0 ? c.address : `${c.address} (${parts.join(", ")})`;
}
