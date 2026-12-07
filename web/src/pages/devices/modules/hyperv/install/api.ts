import { api } from "../../../../../api/client";
import { useApi, useApiMutation } from "../../../../../api/hooks";
import type { WinmodResult } from "../../../../../api/types";
import type { InstallState } from "../access/contract.gen";

// The one-click install of the EasyRMM agent in a Hyper-V virtual machine (ADR-0104, plan section 7). The server decides who may,
// holds the token and follows the install; this file only asks and shows. A password is held by the dialog until it is sent.

export interface DeviceRef {
  id: string;
  name: string;
}

/** One install as the server serves it. It holds no secret. */
export interface Install {
  id: string;
  organizationId: string;
  siteId: string;
  hostId: string;
  hostName: string;
  vmId: string;
  vmName: string;
  os: "windows" | "linux";
  state: InstallState;
  open: boolean;
  step?: string;
  progressKnown: boolean;
  failureCode?: string;
  address?: string;
  cleanupOffered: boolean;
  device: DeviceRef | null;
  linkEvidence?: "install_token_unconfirmed" | "install_token_confirmed";
  mine: boolean;
  createdAt: string;
  updatedAt: string;
  endedAt: string | null;
  enrolledAt?: string;
}

export interface SiteOption {
  id: string;
  name: string;
}

export interface AddressOption {
  url: string;
  default: boolean;
}

export interface InstallOptions {
  vmId: string;
  vmName: string;
  vmState: string;
  /** A refusal code that stops an install now, or absent. */
  blocked?: string;
  sites: SiteOption[];
  addresses: AddressOption[];
  linked: DeviceRef | null;
  online: boolean;
  open: Install | null;
  last: Install | null;
  windows: boolean;
  linux: boolean;
}

/** What the host can read about a VM with no credential. All of it is text the guest wrote, shown escaped and never acted on. */
export interface Probe {
  osHint: "windows" | "linux" | "unknown";
  guestName?: string;
  addresses: string[];
  verifiedAddresses: string[];
  hostPath: boolean;
  vmState: string;
  contact: boolean;
}

/** What the preflight found: green, or the step that is red, with its refusal code and the address looked at. */
export interface Preflight {
  ok: boolean;
  step?: string;
  code?: string;
  address?: string;
  vmId: string;
  os: string;
}

const base = (hostId: string, vmId: string) => `/hyperv/hosts/${encodeURIComponent(hostId)}/vms/${encodeURIComponent(vmId)}/agent-install`;

/** The dialog's start: the sites to choose from, the addresses, what is in the way and the install in progress. */
export function useInstallOptions(hostId: string, vmId: string) {
  return useApi<InstallOptions>(base(hostId, vmId), undefined, { staleTime: 0, refetchOnWindowFocus: false });
}

/** One install, followed every few seconds while it is open. */
export function useInstallState(id: string | null) {
  return useApi<Install>(id ? `/hyperv/agent-installs/${encodeURIComponent(id)}` : null, undefined, {
    refetchInterval: (d) => (d && !d.open ? false : 3_000),
    refetchOnWindowFocus: false,
  });
}

export const FINISHED = new Set(["succeeded", "failed", "timed_out", "canceled", "expired", "lost"]);

/** What a finished run says: its data, or why it did not do what was asked. */
export interface Outcome<T> {
  data: T | null;
  failure: { code: string; message: string } | null;
  lost: string | null;
}

/** Follows a run the server started until the host has answered. */
export async function waitForRun<T>(runId: string, signal?: AbortSignal, pollMs = 700): Promise<Outcome<T>> {
  for (let i = 0; i < 300; i++) {
    if (signal?.aborted) throw new DOMException("Stopped.", "AbortError");
    const r = await api.get<WinmodResult>(`/winmod/runs/${runId}`);
    if (r.ok === true) return { data: r.data as T, failure: null, lost: null };
    if (r.ok === false) return { data: null, failure: r.failure ?? { code: "failed", message: "The action failed." }, lost: null };
    if (FINISHED.has(r.status)) return { data: null, failure: null, lost: r.error ?? "The host did not answer." };
    await new Promise((res) => setTimeout(res, pollMs));
  }
  return { data: null, failure: null, lost: "The host did not answer in time." };
}

export interface Account {
  guestUser: string;
  guestPassword: string;
}

/** Starts the probe (no credential) and follows it. */
export async function probe(hostId: string, vmId: string, signal?: AbortSignal): Promise<Outcome<Probe>> {
  const { runId } = await api.post<{ runId: string }>(`${base(hostId, vmId)}/probe`, {});
  return waitForRun<Probe>(runId, signal);
}

/** Starts the preflight with the guest's account and follows it. It changes nothing in the guest. Answers the run's ID with the outcome. */
export async function check(hostId: string, vmId: string, serverUrl: string, a: Account, signal?: AbortSignal): Promise<{ runId: string; outcome: Outcome<Preflight> }> {
  const { runId } = await api.post<{ runId: string }>(`${base(hostId, vmId)}/check`, { serverUrl, ...a });
  return { runId, outcome: await waitForRun<Preflight>(runId, signal) };
}

export interface InstallRequest extends Account {
  checkRunId: string;
  siteId: string;
  serverUrl: string;
  confirm: string;
}

/** Starts the install: step-up is asked for by the client. */
export function useStartInstall(hostId: string, vmId: string, onDone: (i: Install) => void) {
  return useApiMutation((v: InstallRequest) => api.post<Install>(base(hostId, vmId), v), { invalidate: ["/hyperv"], onSuccess: onDone });
}

export function useCancelInstall(onDone: (i: Install) => void) {
  return useApiMutation((id: string) => api.post<Install>(`/hyperv/agent-installs/${encodeURIComponent(id)}/cancel`, {}), { invalidate: ["/hyperv"], onSuccess: onDone });
}

/** Starts the clean-up with the account typed again, and follows it. */
export async function cleanup(id: string, a: Account, confirm: string, signal?: AbortSignal): Promise<Outcome<{ ok: boolean; removed: number }>> {
  const { runId } = await api.post<{ runId: string }>(`/hyperv/agent-installs/${encodeURIComponent(id)}/cleanup`, { ...a, confirm });
  return waitForRun(runId, signal);
}
