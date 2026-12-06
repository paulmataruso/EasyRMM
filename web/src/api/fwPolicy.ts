// The inbound firewall policy wizard's API (ADR-0101): read the computer's ports, preview a specification, apply it,
// undo it. The server and the computer decide; the console only shows what they report.
import { api } from "./client";
import { useApi, useApiMutation } from "./hooks";
import type { DeviceChange } from "./changes";

/** The computer's own SSH and Remote Desktop ports, as its firewall module last reported them. Empty means unknown. */
export interface PolicyPorts {
  ssh: string[];
  rdp: string[];
}

export type PolicyFrom = "any" | "local" | "management" | "custom";
export type PolicyIcmp = "any" | "management" | "block";

export interface PolicyService {
  id: string;
  from: PolicyFrom;
  addresses: string[];
}

export interface PolicyExtraPort {
  protocol: "tcp" | "udp";
  port: string;
  from: PolicyFrom;
  addresses?: string[];
}

export interface PolicyKeep {
  ref: string;
  disable: boolean;
}

/** What the wizard asks for (fwpolicy.Spec). */
export interface PolicySpec {
  opId: string;
  revertMinutes: number;
  profiles: string[];
  icmpEcho: PolicyIcmp;
  services: PolicyService[];
  extraPorts: PolicyExtraPort[];
  management: string[];
  virtualNetworks: boolean;
  keep: PolicyKeep[];
  acknowledged: string[];
}

export interface PolicyPreviewed {
  opId: string;
  specSha: string;
  spec: PolicySpec;
  job: { id: string } | null;
}

export interface PolicyRefusal {
  code: string;
  message: string;
}

export interface PolicyExistingAllow {
  id: string;
  text?: string;
  offered: boolean;
  why?: string;
}

export interface PolicySession {
  protocol: string;
  port: string;
  from: string;
  covered: boolean;
}

export interface PolicyListening {
  protocol: string;
  port: string;
  address?: string;
  process?: string;
}

export interface PolicyBridge {
  name?: string;
  [k: string]: unknown;
}

/** What the computer reports for a specification (the fields the console reads; the rest is ignored). */
export interface PolicyPreview {
  backend?: string;
  before?: unknown;
  after?: unknown;
  changes?: string[];
  listening?: PolicyListening[];
  /** Windows names each as a sentence; Linux sends the listening socket. */
  willBlock?: (string | PolicyListening)[];
  sessions?: PolicySession[];
  bridges?: (string | PolicyBridge)[];
  existingAllows?: PolicyExistingAllow[];
  unparsed?: { id: string; text?: string }[];
  reloadDrops?: string[];
  warnings?: string[];
  refusals?: PolicyRefusal[];
  serverAddresses?: string[];
}

/** A policy change as the server lists it: the preview and spec are the stored JSON. */
export type PolicyChange = Omit<DeviceChange, "hostState"> & {
  spec: PolicySpec | null;
  specSha: string;
  preview: PolicyPreview | null;
  previewedAt: string | null;
  hostState: Record<string, unknown> | null;
};

export interface PolicyState {
  available: boolean;
  current: PolicyChange | null;
  open: PolicyChange | null;
  recent: PolicyChange[];
}

const POLL_MS = 2000;

/** The computer's policy state; polled while a preview is being waited for. */
export function usePolicyState(deviceId: string, enabled = true, poll = false) {
  return useApi<PolicyState>(`/devices/${deviceId}/firewall/policy`, undefined, {
    enabled,
    refetchInterval: poll ? POLL_MS : false,
  });
}

/** The ports the computer really uses for SSH and Remote Desktop. Never a guess: empty lists mean "not reported". */
export function usePolicyPorts(deviceId: string, enabled = true) {
  return useApi<PolicyPorts>(`/devices/${deviceId}/firewall/policy/ports`, undefined, { enabled });
}

/** The address EasyRMM sees the signed-in person at. */
export function useMyAddress(enabled = true) {
  return useApi<{ address: string }>("/me/address", undefined, { enabled, staleTime: 60_000 });
}

export function usePolicyPreview(deviceId: string) {
  return useApiMutation((spec: PolicySpec) => api.post<PolicyPreviewed>(`/devices/${deviceId}/firewall/policy/preview`, spec), {
    invalidate: [`/devices/${deviceId}/firewall/policy`],
  });
}

export function usePolicyApply(deviceId: string) {
  return useApiMutation((v: { opId: string; specSha: string; confirm: string }) => api.post<{ id: string }>(`/devices/${deviceId}/firewall/policy/apply`, v), {
    invalidate: [`/devices/${deviceId}/firewall/policy`, `/devices/${deviceId}/changes`, "/jobs", "/job-runs"],
  });
}

export function usePolicyUndo(deviceId: string) {
  return useApiMutation((v: { confirm: string }) => api.post<{ id: string }>(`/devices/${deviceId}/firewall/policy/undo`, v), {
    invalidate: [`/devices/${deviceId}/firewall/policy`, `/devices/${deviceId}/changes`, "/jobs", "/job-runs"],
  });
}

/** The ports for the library picker: undefined until the computer has reported them (then SSH and RDP stay unavailable). */
export function useHostPorts(deviceId: string, enabled = true): { ssh: string[]; rdp: string[] } | undefined {
  const q = usePolicyPorts(deviceId, enabled);
  return q.data ? { ssh: q.data.ssh, rdp: q.data.rdp } : undefined;
}

/**
 * The ports the page's own read of the computer gave, else the ones the wizard's route reports (the wizard resolves SSH and Remote
 * Desktop on the route's). Never a guess: with neither, the library's SSH and Remote Desktop entries stay off.
 */
export function hostPortsFrom(own: { ssh?: string[]; rdp?: string[] }, route?: { ssh: string[]; rdp: string[] }): { ssh?: string[]; rdp?: string[] } {
  return { ssh: own.ssh?.length ? own.ssh : route?.ssh, rdp: own.rdp?.length ? own.rdp : route?.rdp };
}
