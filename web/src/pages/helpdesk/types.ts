// Get help (ADR-0121): what the API answers.

export type HelpRequestState = "open" | "in_progress" | "closed";

export interface HelpRequest {
  id: string;
  reference: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
  deviceId: string;
  deviceName: string;
  user: string;
  text: string;
  state: HelpRequestState;
  assigneeId: string | null;
  assigneeName: string;
  closingMessage: string;
  createdAt: string;
  closedAt: string | null;
  screenshots: number;
  canManage: boolean;
  canSeeScreen: boolean;
}

export interface HelpConnect {
  id: string;
  technician: string;
  status: "waiting" | "allow" | "refuse" | "unavailable" | "timeout";
  expiresAt: string;
}

export interface HelpRequestDetail extends HelpRequest {
  events: { at: string; actor: string; kind: string; note: string }[];
  shots: { id: string; width: number; height: number }[];
  connect: HelpConnect | null;
}

export interface HelpSettings {
  enabled: boolean;
  label: string;
  includeServers: boolean;
  screenshotDays: number;
  devices: { ready: number; unavailable: number; unsupported: number };
}

export interface HelpSiteSettings {
  mode: "inherit" | "on" | "off";
  label: string;
  effective: boolean;
}
