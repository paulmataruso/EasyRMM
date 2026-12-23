// The asset record (ADR-0066, slice 2).

export type AssetSource = "agent" | "manual" | "vendor" | "catalog";

export interface AssetSourceValue {
  source: AssetSource;
  value: string;
  state: "reported" | "unknown" | "unsupported" | "unavailable";
  reason?: string;
  observedAt?: string;
  recordedAt: string;
}

/** A field with each source's value and the one that decides. */
export interface AssetField {
  field: string;
  label: string;
  effective: string;
  /** The source of the effective value. */
  source?: AssetSource;
  sources: AssetSourceValue[];
  /** A person's value and the agent's reported one are both set and unequal. */
  differs: boolean;
  editable: boolean;
}

export interface Asset {
  id: string;
  organizationId: string;
  siteId: string;
  siteName: string;
  deviceId: string | null;
  deviceName?: string;
  kind: string;
  status: string;
  name: string;
  manufacturer: string;
  model: string;
  serialNumber: string;
  sku: string;
  chassisType: string;
  assetTag: string;
  smbiosUuid: string;
  purchaseDate: string | null;
  warrantyExpiry: string | null;
  warrantyStatus: string;
  osEolDate: string | null;
  notes: string;
  warrantyState: "" | "active" | "expiring" | "expired";
  ageStatus: "" | "ok" | "aging" | "end_of_life";
  osSupport: "" | "supported" | "ending" | "ended";
  fields?: AssetField[];
  canManage: boolean;
  createdAt: string;
  updatedAt: string;
}

export interface AssetPage {
  items: Asset[];
  total: number;
}

export interface AssetPatch {
  kind?: string;
  status?: string;
  notes?: string;
  /** A field set to null removes its manual value. */
  fields?: Record<string, string | null>;
  confirmDuplicateSerial?: boolean;
  /** Saves notes whose new lines look like secrets, after the person saw which. */
  acknowledgeSecrets?: boolean;
}

export interface AssetAgePolicy {
  agingMonths: number;
  eolMonths: number;
}

/** A maker's warranty API credentials as the console sees them: never the secret (ADR-0118). */
export interface WarrantyVendor {
  vendor: "dell" | "lenovo";
  configured: boolean;
  clientId?: string;
  lastAt?: string;
  lastError?: string;
}

export interface WarrantySettings {
  vendors: WarrantyVendor[];
  /** The day of the operating system lifecycle table this release carries. */
  tableDate: string;
}

/** What is known of an asset's warranty lookup. */
export interface WarrantyDetail {
  vendor?: "dell" | "lenovo" | "hp";
  configured: boolean;
  state: "reported" | "unknown" | "unsupported" | "unavailable";
  reason?: string;
  startDate?: string;
  endDate?: string;
  shipDate?: string;
  serviceLevel?: string;
  lookedUpAt?: string;
  tableDate: string;
}
