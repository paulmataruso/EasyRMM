/** computer_get's result: it never holds a LAPS password or a recovery key, only whether there is one. */
export interface ComputerDetail {
  id: string;
  sam: string;
  name: string;
  dnsName: string;
  os: string;
  osVersion: string;
  ou: string;
  enabled: boolean;
  controller: boolean;
  lastLogonApproxAt: string | null;
  passwordLastSetAt: string | null;
  createdAt: string | null;
  description: string;
  managedBy: string;
  laps: "windows" | "legacy" | "none";
  recoveryKeys: number;
  protectedFromDelete: boolean;
  /** Why the computer is never changed; empty when it may be. */
  refusal: string;
}
