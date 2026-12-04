// A site's management controllers (BMCs) read over Redfish (ADR-0098). The account's secret and user name are never in
// these records.

/** One judged thing of a controller's reading: a temperature, a fan or a power supply. */
export interface BmcItem {
  kind: string;
  label: string;
  state: string;
  reason?: string;
  detail?: string;
  facts?: Record<string, unknown>;
}

/** One entry of the controller's System Event Log. */
export interface BmcEvent {
  severity: "ok" | "warning" | "critical" | "unknown";
  created: string;
  code?: string;
  message: string;
}

export interface Bmc {
  id: string;
  siteId: string;
  name: string;
  /** host or host:port. */
  address: string;
  credentialId: string;
  /** The computer it belongs to; null for a standalone "server hardware" record. */
  deviceId: string | null;
  deviceName: string;
  /** The pinned certificate's SHA-256, empty before the first reading. */
  pin: string;
  /** The last certificate the controller presented. */
  seen: string;
  /** The controller now presents another certificate: its reading is stopped until the pin is reset. */
  pinChanged: boolean;
  readAt: string | null;
  /** "read", or why it was not (reason, detail). Empty before the first reading. */
  state: string;
  reason: string;
  detail: string;
  model: string;
  powerState: string;
  health: string;
  items: BmcItem[];
  events: BmcEvent[];
  route: string;
}

/** GET /sites/{id}/bmcs. */
export interface SiteBmcs {
  readerDeviceId: string | null;
  readerName: string;
  canManage: boolean;
  items: Bmc[];
}

export interface BmcInput {
  name: string;
  address: string;
  deviceId: string | null;
  credentialId: string | null;
  username: string;
  password: string;
}

export interface BmcPatch {
  name?: string;
  address?: string;
  /** "" makes the record standalone. */
  deviceId?: string;
  credentialId?: string;
  username?: string;
  password?: string;
}
