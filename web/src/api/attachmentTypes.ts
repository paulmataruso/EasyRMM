// Attachments and storage (ADR-0066, slice 3).

export type AttachmentSubject = "asset" | "site" | "organization" | "page" | "device";

export interface Attachment {
  id: string;
  organizationId: string;
  siteId: string | null;
  assetId: string | null;
  pageId?: string | null;
  deviceId?: string | null;
  subject: AttachmentSubject;
  name: string;
  contentType: string;
  size: number;
  hasThumbnail: boolean;
  previewable: boolean;
  replacesId: string | null;
  /** A newer version replaces this one. */
  superseded: boolean;
  uploadedBy: string;
  uploadedAt: string;
  deletedAt?: string;
  canManage: boolean;
}

export interface StorageUsage {
  usedBytes: number;
  quotaBytes: number;
  /** Only for who may change the limit. */
  deployment?: { usedBytes: number; limitBytes: number };
}
