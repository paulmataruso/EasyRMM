// Shapes of the EasyRMM API (server/internal/...). Keep in step with the Go json tags.

export type Permission =
  | "org.view"
  | "org.manage"
  | "org.create"
  | "site.view"
  | "site.manage"
  | "device.view"
  | "device.edit"
  | "device.retire"
  | "device.harden"
  | "device.configure"
  | "device.remote_desktop"
  | "device.rdp_credentials.save"
  | "device.rdp_credentials.use"
  | "device.rdp_credentials.manage_shared"
  | "device.recovery_key.read"
  | "device.recovery_key.approve"
  | "device.bitlocker.manage"
  | "quickassist.view"
  | "quickassist.link.create"
  | "quickassist.link.permanent"
  | "quickassist.session"
  | "quickassist.session.takeover"
  | "quickassist.engine.select"
  | "quickassist.install"
  | "notification.manage"
  | "device.terminal"
  | "device.files"
  | "script.view"
  | "script.manage"
  | "script.run"
  | "job.view"
  | "job.manage"
  | "job.view_sensitive"
  | "software.view"
  | "software.manage"
  | "patch.view"
  | "patch.manage"
  | "patch.configure"
  | "patch.force_restart"
  | "monitoring.view"
  | "monitoring.manage"
  | "alert.view"
  | "alert.manage"
  | "enrollment.manage"
  | "user.view"
  | "user.manage"
  | "audit.view"
  | "report.view"
  | "report.manage"
  | "doc.view"
  | "doc.manage"
  | "doc.view_restricted"
  | "doc.credential_reveal"
  | "log.view"
  | "registry.view"
  | "registry.edit"
  | "eventlog.view"
  | "log.view_sensitive"
  | "eventlog.manage"
  | "eventlog.clear_security"
  | "disk.selftest"
  | "winutil.run"
  | "defender.view"
  | "defender.manage"
  | "defender.view_sensitive"
  | "defender.weaken"
  | "ad.view"
  | "ad.manage"
  | "ad.reset_password"
  | "ad.view_sensitive"
  | "ad.helpdesk"
  | "ca.view"
  | "ca.manage"
  | "adrms.view"
  | "dns.view"
  | "dns.manage"
  | "adfs.view"
  | "adlds.view"
  | "nps.view"
  | "dhcp.view"
  | "dhcp.manage"
  | "shares.view"
  | "shares.manage"
  | "print.view"
  | "print.manage"
  | "backup.view"
  | "backup.manage"
  | "backup.view_sensitive"
  | "backup.destroy"
  | "print.view_sensitive"
  | "print.destroy"
  | "gpo.view"
  | "gpo.edit"
  | "gpo.link"
  | "gpo.manage"
  | "hyperv.view"
  | "hyperv.operate"
  | "hyperv.manage"
  | "hyperv.destroy"
  | "hyperv.console"
  | "hyperv.trust"
  | "capture.run"
  | "capture.view"
  | "compliance.view"
  | "compliance.scan"
  | "compliance.fix"
  | "compliance.fix_high"
  | "compliance.fix_approve"
  | "compliance.edit"
  | "compliance.attest"
  | "compliance.approve"
  | "compliance.export"
  | "compliance.admin"
  | "automation.view"
  | "automation.manage"
  | "settings.manage";

export type Role =
  "super_admin" | "org_admin" | "site_admin" | "technician" | "read_only" | "key_reader" | "key_approver";
export type ScopeKind = "global" | "organization" | "site";
export type SessionState = "mfa_required" | "mfa_enrollment" | "active";

export interface List<T> {
  items: T[];
  next?: string;
}

export interface AuthUser {
  id: string;
  email: string;
  displayName: string;
  status: string;
  /** Has a second factor of either kind. */
  mfaEnabled: boolean;
  /** An authenticator app is set up. */
  totp: boolean;
  /** Registered security keys and passkeys. */
  securityKeys: number;
  /** How many of them were made for an earlier console name (ADR-0061). */
  keysFromOldName?: number;
  /** Offer a passkey after sign-in: the server supports them, the user has none and has not put the offer off. */
  passkeyPrompt?: boolean;
}

export interface SessionView {
  state: SessionState;
  user: AuthUser;
  csrfToken: string;
  expiresAt: string;
  permissions: Permission[];
  /** Permissions held platform-wide, not only in some organizations or sites. */
  globalPermissions: Permission[];
  /** Where each permission that is not platform-wide holds: whole organizations, and individual sites. */
  scopedPermissions?: Partial<Record<Permission, { organizations: string[]; sites: string[] }>>;
  isSuperAdmin: boolean;
  /** Optional parts of the server that are turned on. */
  features: Features;
}

export interface Features {
  /** MeshCentral is configured, so remote sessions can be offered. */
  remoteAccess: boolean;
}

export interface AuthOptions {
  passwordResetAvailable: boolean;
  mfaRequired: boolean;
  passwordMinLength: number;
  webauthn?: WebAuthnStatus;
  /** Names that passkeys are registered under besides this one, after a move to a new name (ADR-0061). */
  legacyPasskeys?: string[];
}

/** Whether security keys and passkeys can be used (ADR-0032), and at which address. */
export interface WebAuthnStatus {
  available: boolean;
  origin?: string;
  reason?: string;
}

export interface SecurityKey {
  id: string;
  name: string;
  createdAt: string;
  lastUsedAt?: string;
  /** Copied between the person's devices by their platform or password manager. */
  synced: boolean;
  /** The name's relying party ID it was registered under; after a move, the old name's (ADR-0061). */
  rpId?: string;
  lastUsedOrigin?: string;
}

export interface SecurityKeyAdded {
  key: SecurityKey;
  /** Issued when this is the account's first second factor; otherwise empty. */
  recoveryCodes: string[];
  session: SessionView;
}

export interface SetupStatus {
  required: boolean;
  passwordMinLength: number;
}

export interface TotpEnrollment {
  secret: string;
  uri: string;
  qrCodeSvg: string;
}

export interface RecoveryCodes {
  recoveryCodes: string[];
}

export interface ConfirmTotpResult extends RecoveryCodes {
  session: SessionView;
}

export interface SessionItem {
  id: string;
  state: SessionState;
  createdAt: string;
  lastSeenAt: string;
  expiresAt: string;
  idleExpiresAt: string;
  sourceIp?: string;
  userAgent: string;
  current: boolean;
}

export type Weekday =
  | "monday"
  | "tuesday"
  | "wednesday"
  | "thursday"
  | "friday"
  | "saturday"
  | "sunday";

/** One period of opening, "HH:MM" to "HH:MM"; an end at or before the start runs past midnight. */
export interface OpeningPeriod {
  start: string;
  end: string;
}

/** A weekly schedule (ADR-0066): up to four periods a day, in the organization's or the site's time zone. */
export type BusinessHours = Record<Weekday, OpeningPeriod[]>;

/** The customer's contact information and hours (ADR-0066): empty without doc.view. */
export interface OrganizationDetails {
  mainPhone: string;
  mainEmail: string;
  website: string;
  /** Null when the organization keeps no hours. */
  businessHours: BusinessHours | null;
  afterHoursNote: string;
}

export interface Organization extends OrganizationDetails {
  id: string;
  name: string;
  /** IANA time zone; patching's monthly reports use it. */
  timezone: string;
  /** The organization's own primary contact, for the list; null when it has none or without doc.view. */
  primaryContact: { name: string; email: string; phone: string } | null;
  /** Whether the server starts repairs of the organization's devices by itself (ADR-0069); org.manage changes it. */
  autoRepair: boolean;
  /** Whether the agent shows the device's details on the desktop during a remote desktop session and puts the user's wallpaper back after (ADR-0111); org.manage changes it. */
  sessionWallpaper: boolean;
  /** Whether Hyper-V Replica may be set up over Kerberos and HTTP, which is not encrypted on the network (wave 2); org.manage changes it. */
  hypervAllowUnencryptedReplica: boolean;
  siteCount: number;
  createdAt: string;
  updatedAt: string;
  canManage: boolean;
  /** Names are unique on the server, so only Super Administrators rename. */
  canRename: boolean;
  /** Whether the business hours hold now; null when none are kept. */
  openNow: boolean | null;
  /** doc.manage at the organization: may change the details and the organization's contacts. */
  canManageDocumentation: boolean;
}

export interface OrganizationInput {
  name: string;
  timezone: string;
  /** Left out, it is not changed. */
  autoRepair?: boolean;
  /** Left out, it is not changed. */
  sessionWallpaper?: boolean;
  /** Left out, it is not changed. */
  hypervAllowUnencryptedReplica?: boolean;
}

/** A site's address and hours (ADR-0066): empty without doc.view. */
export interface SiteDetails {
  /** Free text, for an address the fields do not fit. */
  address: string;
  addressLine1: string;
  addressLine2: string;
  city: string;
  region: string;
  postalCode: string;
  /** ISO 3166-1 alpha-2, or empty. */
  countryCode: string;
  /** Null when the site uses its organization's hours. */
  businessHours: BusinessHours | null;
  afterHoursNote: string;
}

export interface Site extends SiteDetails {
  id: string;
  organizationId: string;
  organizationName: string;
  name: string;
  timezone: string;
  deviceGroupCount: number;
  createdAt: string;
  updatedAt: string;
  canManage: boolean;
  /** Whether the site's hours, or its organization's, hold now in the site's time zone; null when neither keeps any. */
  openNow: boolean | null;
  /** The site keeps no hours of its own and openNow reads its organization's. */
  hoursFromOrganization: boolean;
  /** doc.manage at the site: may change the details, its places and its contacts. */
  canManageDocumentation: boolean;
}

export interface SiteInput {
  name: string;
  timezone: string;
}

export type ContactPriority = "primary" | "secondary" | "none";

/** Someone to call at the customer (ADR-0066), at the organization or at one of its sites. */
export interface Contact {
  id: string;
  organizationId: string;
  /** Null for a contact of the whole organization. */
  siteId: string | null;
  siteName: string;
  name: string;
  jobTitle: string;
  email: string;
  officePhone: string;
  mobilePhone: string;
  note: string;
  priority: ContactPriority;
  emergency: boolean;
  createdAt: string;
  updatedAt: string;
  canManage: boolean;
}

export interface ContactInput {
  /** Only when creating: the site, or null for the organization. */
  siteId?: string | null;
  name: string;
  jobTitle: string;
  email: string;
  officePhone: string;
  mobilePhone: string;
  note: string;
  priority: ContactPriority;
  emergency: boolean;
  /** Saves a note whose lines look like secrets, after the person saw which. */
  acknowledgeSecrets?: boolean;
}

export type PlaceKind = "building" | "floor" | "room" | "rack" | "other";

/** Somewhere within a site (ADR-0066), at most four deep. */
export interface Place {
  id: string;
  organizationId: string;
  siteId: string;
  /** Null at the top of the site. */
  parentId: string | null;
  kind: PlaceKind;
  name: string;
  depth: number;
  createdAt: string;
  updatedAt: string;
}

export interface PlaceInput {
  parentId: string | null;
  kind: PlaceKind;
  name: string;
  /** Saves a name that looks like a secret, after the person saw it. */
  acknowledgeSecrets?: boolean;
}

export interface DeviceGroup {
  id: string;
  organizationId: string;
  siteId: string;
  name: string;
  description: string;
  createdAt: string;
  updatedAt: string;
}

/** A device group, as the tree shows it. */
export interface DeviceTreeGroup {
  id: string;
  organizationId: string;
  siteId: string;
  name: string;
  description: string;
}

/** The devices directly in a site (groupId null: those in no group) or in one of its groups, and how many are online. */
export interface DeviceTreeCount {
  siteId: string;
  groupId: string | null;
  total: number;
  online: number;
}

/** What the tree needs beyond the organizations and sites (ADR-0069). */
export interface DeviceTreeData {
  groups: DeviceTreeGroup[];
  counts: DeviceTreeCount[];
}

/** One device group with what its page shows (GET /device-groups/{id}, ADR-0072). */
export interface DeviceGroupDetail extends DeviceGroup {
  organizationName: string;
  siteName: string;
  deviceCount: number;
  /** When group-wide verbose agent logging ends, when it is on. */
  verboseUntil: string | null;
  canManage: boolean;
  /** device.edit at the group's site: the group's agent settings. */
  canEditDevices: boolean;
}

export interface DeviceGroupInput {
  name: string;
  description: string;
}

export interface Assignment {
  role: Role;
  organizationId?: string;
  organizationName?: string;
  siteId?: string;
  siteName?: string;
}

export interface User {
  id: string;
  email: string;
  displayName: string;
  status: "active" | "disabled";
  mfaEnabled: boolean;
  passwordSet: boolean;
  locked: boolean;
  lastLoginAt: string | null;
  createdAt: string;
  assignments: Assignment[];
  hiddenAssignments: number;
  canManage: boolean;
  isSelf: boolean;
}

export interface InviteInput {
  email: string;
  displayName: string;
  assignments: Assignment[];
}

export interface InviteResult {
  user?: User;
  link?: string;
  emailed: boolean;
  /** Why the link was not emailed, when it was not. */
  mailProblem?: MailProblem;
  /** The limit that stopped it, in words, when one did. */
  mailReason?: string;
}

/** Why a link was not emailed: there is no mail server, or it did not take the message. */
export type MailProblem = "no_mail_server" | "not_sent";

export interface RoleView {
  role: Role;
  name: string;
  description: string;
  rank: number;
  scopes: ScopeKind[];
  permissions: Permission[];
}

export type AuditOutcome = "success" | "failure" | "denied";

export interface AuditEntry {
  id: number;
  occurredAt: string;
  actorType: "user" | "agent" | "system";
  actorId?: string;
  actorLabel: string;
  organizationId?: string;
  siteId?: string;
  deviceId?: string;
  action: string;
  targetType: string;
  targetId: string;
  outcome: AuditOutcome;
  sourceIp?: string;
  userAgent: string;
  details: Record<string, unknown> | null;
}

/** A restore of the database, seen in the audit log (ADR-0062). */
export interface AuditRestore {
  id: number;
  occurredAt: string;
  action: "audit_log.restored" | "updater.rolled_back";
  resumesAfter: { id: number; occurredAt: string } | null;
  firstAfterId: number | null;
  discarded: "yes" | "no" | "unknown";
}

/** Whether the server refuses audit records, and why (ADR-0062). */
export interface AuditState {
  restricted: boolean;
  reason?: "identity_missing";
}

export interface AuditRestoredResult {
  /** The new audit_log.restored record. */
  id: number;
  forwardingStopped: boolean;
}

export interface AuditVerifyResult {
  checked: number;
  firstBadId?: number;
  /** Every restore in the whole log, whatever range was checked. */
  restores: AuditRestore[];
}

export type Platform = "windows" | "linux" | "macos" | "other";
/** A remote session: MeshAgent's desktop, Windows Remote Desktop (RDP), a terminal, or files. */
export type RemoteKind = "desktop" | "rdp" | "terminal" | "files";

/** What notification rules call a device: a server or a workstation. */
export type DeviceKind = "server" | "workstation";

export interface Device {
  id: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
  deviceGroupId: string | null;
  deviceGroupName?: string;
  name: string;
  hostname: string;
  osDescription: string;
  platform: Platform;
  /** The EasyRMM agent or remote access reported in recently. */
  online: boolean;
  /** The EasyRMM agent, when the device enrolled with one. */
  agent: DeviceAgent | null;
  remoteAgent: boolean;
  remoteOnline: boolean;
  lastSeenAt: string | null;
  createdAt: string;
  updatedAt: string;
  canDesktop: boolean;
  canTerminal: boolean;
  canFiles: boolean;
  /** The caller may run scripts here and the device has the EasyRMM agent. */
  canRunScripts: boolean;
  /** The caller may update the device's agent (device.edit) and it has one (ADR-0027). */
  canUpdateAgent: boolean;
  /** The caller may repair remote access here: device.edit, the EasyRMM agent, remote access on (ADR-0069). */
  canReconnectRemote: boolean;
  /** device.edit here, the EasyRMM agent, and a linked EasyPatch agent (ADR-0069). */
  canRepairPatching: boolean;
  /** patch.manage here, the EasyRMM agent, and a linked EasyPatch agent: the EasyPatch agent can repair the EasyRMM agent (ADR-0069). */
  canRepairEasyRmm: boolean;
  /** The caller may ask the device's agent to restart itself (Windows and Linux). */
  canRestartAgent: boolean;
  /** patch.manage here and the device lacks a linked EasyPatch agent: Repair installs it or checks its link (ADR-0096). */
  canInstallPatching: boolean;
  /** The both-agents check: whether the device has its EasyPatch agent, linked to it (ADR-0096). */
  patchingAgent: PatchingAgentCheck;
  /** Whether remote access is connected and, when not, why; null without the EasyRMM agent (ADR-0069). */
  remote: RemoteStatus | null;
  /** The caller may install and remove software here (software.manage), on Windows or Linux with the agent (ADR-0028). */
  canManageSoftware: boolean;
  /** The caller may check the device's hardening (script.run), on Linux with the agent (ADR-0051). */
  canCheckHardening: boolean;
  /** The caller may apply and undo hardening here (device.harden), on Linux with the agent (ADR-0051). */
  canHarden: boolean;
  /** The device's kind, server or workstation; "" when nothing says (ADR-0053). */
  kind: DeviceKind | "";
  /** Someone set the kind, so it wins over what the agent reports. */
  kindSet: boolean;
  /** The caller may set the kind (monitoring.manage here). */
  canSetKind: boolean;
  /** The caller may remove the device (device.retire; ADR-0050). */
  canRemove: boolean;
  /** The removal under way, while the device waits for its agent to uninstall itself (ADR-0050). */
  removal: DeviceRemoval | null;
  /** Set when the same computer enrolled again and this is the older record; it never counts as online (ADR-0056). */
  replaced?: DeviceReplaced | null;
  /** What hardening jobs found here, summed up; null until one reported (ADR-0051). */
  hardening: HardeningSummary | null;
  /** Its disks' health, summed up; null while its agent has reported none (ADR-0065). */
  diskHealth: DiskHealthSummary | null;
  /** The rest of its hardware (batteries, memory errors, sensors, power supplies, RAID), summed up as the disks are; null
   * while its agent has reported none (ADR-0065). */
  hardwareHealth: DiskHealthSummary | null;
  /** Its security posture (ADR-0082): one word and score; null where posture does not cover the device. */
  posture: PostureSummary | null;
  /** Its stored compliance results in the packs its organization selected (ADR-0078); null where there are none or the viewer may not see them. */
  compliance: { failing: number; total: number; checkedAt: string } | null;
  /** Defender's state: protected, passive, off, tamper_off or signatures_old (ADR-0074); null where nothing is stored. */
  defender: string | null;
  /** Its Windows backup's state: ok, stale, failed, overdue or not_configured (ADR-0077); null where it has none. */
  backup: string | null;
}

/** The compliance engine's words for a result (ADR-0078, section 9), which security posture shares. */
export type PostureWord = "meets" | "does not meet" | "cannot tell";

/** A device's security posture as the Devices list shows it. percent is null when nothing applies. */
export interface PostureSummary {
  word: PostureWord;
  percent: number | null;
  failing: number;
  cannotTell: number;
  checkedAt: string | null;
}

/** A control that is not passing, with why. state is stale when its result is older than the freshness window. */
export interface PostureReason {
  controlId: string;
  label: string;
  state: string;
  word: PostureWord;
  weight: number;
  detail?: string;
}

/** A device's posture with its reasons (GET /devices/{id}/posture). */
export interface DevicePosture {
  covered: boolean;
  phrase: string;
  posture: (PostureSummary & { reasons: PostureReason[]; meeting: number; notApplicable: number }) | null;
}

/** One change in a device's posture (GET /devices/{id}/posture/history), newest first. */
export interface PostureHistoryEntry {
  word: PostureWord;
  percent: number | null;
  failing: number;
  cannotTell: number;
  checkedAt: string | null;
  recordedAt: string;
}

export interface PostureHistoryList {
  items: PostureHistoryEntry[];
}

/** Why a device's remote access is not connected (ADR-0069, "MeshAgent watchdog"). */
export type RemoteReason =
  | "connected"
  | "device_offline"
  | "unknown"
  | "not_installed"
  | "not_running"
  | "other_server"
  | "other_group"
  | "not_connected";

export interface RemoteStatus {
  reason: RemoteReason;
  /** The reason in a sentence, without a time. */
  message: string;
  /** When MeshCentral's view of the device last changed; set for not_connected. */
  since: string | null;
  /** The MeshCentral host MeshAgent's settings name, when its agent reported it. */
  host?: string;
  /** The last error MeshAgent had on the device, when reported. */
  error?: string;
  /** When the EasyRMM agent last reported MeshAgent's state. */
  reportedAt: string | null;
}

/** A repair of one of a device's agents (ADR-0069, Part R). */
export type RepairTarget = "easyrmm-agent" | "meshagent" | "easypatch-agent";
export type RepairStepName = "restart" | "repair";
export type RepairStepState = "pending" | "sent" | "done" | "failed";
export type RepairState = "running" | "succeeded" | "failed";
export type RepairTrigger = "manual" | "automatic";

export interface Repair {
  id: string;
  target: RepairTarget;
  carriedBy: RepairTarget;
  trigger: RepairTrigger;
  state: RepairState;
  steps: {
    id: string;
    step: RepairStepName;
    state: RepairStepState;
    sentAt?: string;
    doneAt?: string;
    error?: string;
    note?: string;
  }[];
  startedAt: string;
  endedAt: string | null;
  /** Why a failed repair failed. */
  error: string;
}

export type PatchingAgentState = "linked" | "not_linked" | "installing" | "install_failed" | "missing" | "not_applicable";

/** A device's both-agents check: the state of its EasyPatch agent, and in words what is missing or wrong. */
export interface PatchingAgentCheck {
  state: PatchingAgentState;
  reason: string;
}

/** A platform and architecture that devices run and the patching engine has no agent package for (ADR-0096). */
export interface PackageGap {
  platform: string;
  arch: string;
  /** deb or rpm for a Linux gap that only that family feels. */
  format?: "deb" | "rpm";
  devices: number;
  without: number;
  message: string;
}

/** What pressing Repair does for a device now (ADR-0069, amended 2026-11-26). */
export interface RepairPlan {
  down: RepairTarget[];
  repairs: { target: RepairTarget; carriedBy: RepairTarget }[];
  later: RepairTarget[] | null;
  running: RepairTarget[] | null;
  /** Repair installs the EasyPatch agent, or checks its link again where it is there but not linked (ADR-0096). */
  installPatching: boolean;
  summary: string;
  /** A code when nothing can be started: nothing_to_repair, no_running_agent, repair_running, ... */
  refusal?: string;
}

/** What pressing Repair did: the plan and the repairs it started. */
export interface RepairOutcome {
  id: string;
  plan: RepairPlan;
  repairs: Repair[];
  /** How the step for a missing EasyPatch agent went; absent when the plan had none. */
  patching?: { action: "install" | "relink"; ok: boolean; message: string };
}

/**
 * A device's disk health (ADR-0065, "A device's disk health"): the highest of its disks' shown states in the order
 * failing, warning, unknown, healthy, else unavailable if any disk is, else unsupported; and how many disks show each
 * state.
 */
export interface DiskHealthSummary {
  label: DiskState;
  states: Partial<Record<DiskState, number>>;
}

/** The Devices list's disk health filter: a label, or a device whose agent reported none. Unavailable and unsupported
 * find a device with any disk in that state. */
export type DiskHealthFilter = DiskState | "not_reported";

/** When a device's latest hardening job reported, and how many modules are in each state. */
export interface HardeningSummary {
  checkedAt: string;
  states: Partial<Record<HardeningState, number>>;
}

/** The Devices list's hardening filter. */
export type HardeningFilter = "attention" | "in_place" | "unchecked";

/** A device's removal, while its agent has not confirmed it (ADR-0050). */
/** A device record replaced by a newer enrollment of the same computer. */
export interface DeviceReplaced {
  at: string;
  /** The newer record; null once it was removed. */
  by: string | null;
}

export interface DeviceRemoval {
  requestedAt: string;
  /** When a heartbeat answer first carried the instruction; null until the agent checks in. */
  sentAt: string | null;
  /** The agent could not uninstall itself: when it said so, and why. */
  reportedAt: string | null;
  error: string;
}

/** What asking to remove a device did: the device waits for its agent, or had none and is gone. */
export interface DeviceRemovalResult {
  status: "asked" | "removed";
  device?: Device;
}

/** What removing several devices at once did (ADR-0050), one result per device. */
export interface DevicesBulkRemovalOutcome {
  asked: number;
  removed: number;
  failed: number;
  results: { id: string; name?: string; ok: boolean; status?: "asked" | "removed"; code?: string; message?: string }[];
}

/** A removed Windows device whose EasyRMM MeshAgent may remain on the computer (ADR-0071). */
export interface LeftBehindDevice {
  id: string;
  name: string;
  organizationId: string;
  siteId: string;
  removedAt: string;
}

export interface DeviceAgent {
  /** The address the agent last reached the server on; empty until it has checked in since the server began to record it (ADR-0061). */
  server?: string;
  version: string;
  arch: string;
  /** SHA-256 of the agent's executable; empty for agents too old to update themselves. */
  sha256: string;
  online: boolean;
  lastSeenAt: string | null;
  enrolledAt: string;
  /** Where the agent stands against the server's build; null when the server has none for its platform. */
  update: AgentUpdate | null;
  /**
   * The job capabilities the agent's build said it takes, with its polls (ADR-0064): "job.pwsh" for PowerShell 7 scripts.
   * Null when the build it runs now has not said, as an agent of a release before this one never does.
   */
  accepts: string[] | null;
  /** Whether the last inventory listed a usable PowerShell 7; null when it listed no PowerShell (an older agent, or none yet). */
  powerShell7: boolean | null;
  /**
   * Where no PowerShell 7 is usable but one is blocked, why: what it would load fails the agent's check, or a file of it is
   * open in another program, has more than one hard link or could not be checked, and PowerShell 7 scripts fail there without
   * falling back to Windows PowerShell 5.1 (ADR-0064). Absent otherwise.
   */
  powerShell7Blocked?: string;
  /** The package that installed the agent (ADR-0056); empty for the install command, or an agent that has not said. */
  installer?: "deb" | "rpm" | "msi" | "";
  /** When the device first ran the build the server serves; null while it has not (a new device), absent from an older server. */
  ranServerBuildAt?: string | null;
  /** When the agent said it was uninstalled without a request from the console (ADR-0053); null otherwise. */
  uninstalledAt?: string | null;
  /** How the agent that was uninstalled had been installed. */
  uninstalledInstaller?: string;
}

/**
 * Where an agent stands against the build the server serves (ADR-0027). "waiting": only signed Windows builds are handed
 * out and none is for its architecture yet (ADR-0049).
 */
export type AgentUpdateStatus =
  | "current"
  | "available"
  | "queued"
  | "updating"
  | "failed"
  | "unsupported"
  | "waiting";

export interface AgentUpdate {
  status: AgentUpdateStatus;
  /** The server's build's version, "" when unknown. */
  version: string;
  attempts: number;
  error: string;
  requested: boolean;
  /** The release's version while only signed builds are handed out and none was signed from it yet. */
  waitingFor?: string;
}

export type AgentUpdateMode = "automatic" | "manual" | "off";

export interface AgentUpdatePolicy {
  mode: AgentUpdateMode;
  maxConcurrent: number;
  /** Hand out signed Windows builds only (ADR-0049). */
  signedOnly: boolean;
}

/** The rollout's setting and the fleet's state. Fleet keys are statuses, and "none" for devices without a build. */
export interface AgentUpdateSettings extends AgentUpdatePolicy {
  stored: boolean;
  updatedAt: string | null;
  updatedBy?: string;
  version: string;
  /** The builds handed out: a signed Windows build in place of the release's. */
  builds: AgentBuild[];
  /** The release's builds, whatever is handed out: its Windows builds are what an operator signs. */
  release: AgentBuild[];
  /** The signed Windows builds the server keeps, newest first. */
  signed: SignedAgentBuild[];
  /** Windows architectures with no build handed out: only signed builds are, and there is none for them. */
  withheld: string[];
  fleet: Partial<Record<AgentUpdateStatus | "none", number>>;
}

/** The certificate that signed a Windows build (ADR-0049). */
export interface AgentSigner {
  subject: string;
  issuer: string;
  /** SHA-1 of the certificate, as Windows shows it. */
  thumbprint: string;
  notBefore: string;
  notAfter: string;
  timestamped: boolean;
}

/** A Windows build an operator signed and uploaded (ADR-0049). */
export interface SignedAgentBuild {
  id: string;
  arch: string;
  version: string;
  sha256: string;
  releaseSha256: string;
  size: number;
  signer: AgentSigner;
  uploadedAt: string;
  uploadedBy?: string;
  /** The server hands it out now. */
  served: boolean;
}

export type EnrollmentTokenStatus =
  "active" | "expired" | "revoked" | "used_up";

export interface EnrollmentToken {
  id: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
  deviceGroupId: string | null;
  deviceGroupName?: string;
  name: string;
  expiresAt: string;
  maxUses: number | null;
  uses: number;
  createdByName?: string;
  createdAt: string;
  lastUsedAt: string | null;
  revokedAt: string | null;
  status: EnrollmentTokenStatus;
  /** The secret was kept, so an active token's install commands can be shown again (ADR-0047). */
  kept: boolean;
}

export interface EnrollmentTokenInput {
  name: string;
  deviceGroupId: string | null;
  expiresInDays: number;
  maxUses: number | null;
}

/** A token with its secret: when it is created, and when it is shown again. */
export interface NewEnrollmentToken {
  token: EnrollmentToken;
  secret: string;
  serverUrl: string;
}

/**
 * A token for a generic install command: devices that use it wait until someone approves them
 * into a site (ADR-0024).
 */
export interface ApprovalToken {
  id: string;
  name: string;
  expiresAt: string;
  maxUses: number | null;
  uses: number;
  /** Devices that used it and still wait for a decision. */
  waiting: number;
  createdByName?: string;
  createdAt: string;
  lastUsedAt: string | null;
  revokedAt: string | null;
  status: EnrollmentTokenStatus;
  /** The secret was kept, so an active token's install commands can be shown again (ADR-0047). */
  kept: boolean;
}

export interface ApprovalTokenInput {
  name: string;
  expiresInDays: number;
  maxUses: number | null;
}

/** An approval token with its secret: when it is created, and when it is shown again. */
export interface NewApprovalToken {
  token: ApprovalToken;
  secret: string;
  serverUrl: string;
}

export type EnrollmentRequestState = "pending" | "rejected";

/** An existing device with the same name as a waiting one: perhaps a reinstall. */
export interface EnrollmentRequestMatch {
  deviceId: string;
  name: string;
  organizationName: string;
  siteName: string;
}

/** A device that ran a generic install command and waits for approval. */
export interface EnrollmentRequest {
  id: string;
  /** The device code the agent printed, for telling machines apart. */
  code: string;
  hostname: string;
  os: string;
  platform: string;
  arch: string;
  agentVersion: string;
  sourceIp?: string;
  state: EnrollmentRequestState;
  tokenId: string;
  tokenName: string;
  createdAt: string;
  lastSeenAt: string;
  /** The agent asked within the last two minutes. */
  online: boolean;
  decidedAt?: string;
  decidedByName?: string;
  matches: EnrollmentRequestMatch[];
}

export interface EnrollmentRequestList {
  items: EnrollmentRequest[];
  /** Devices waiting for a decision, whichever list was asked for. */
  waiting: number;
}

export interface ApproveInput {
  ids: string[];
  siteId: string;
  deviceGroupId: string | null;
}

export interface EnrollmentDecision {
  decided: string[];
  devices?: string[];
  /** Requests someone else decided first, or that were gone. */
  skipped: string[];
}

export interface AgentBuild {
  os: string;
  arch: string;
  file: string;
  size: number;
  sha256: string;
  /** The builds' version from the server's VERSION file, "" when unknown. */
  version: string;
  /** The operator's signature on a Windows build they signed (ADR-0049); absent for the release's build. */
  signed?: AgentSigner;
}

/** An address the server answers on: its public URL, or one of its IP addresses (ADR-0016). */
export interface ServerAddress {
  url: string;
  /** curl public-key pin when the address uses the server's own certificate authority. */
  pin?: string;
  /** The same key's pin for the Windows PowerShell command: the hex SHA-256 of the public key. */
  keyPin?: string;
}

/** The server's own certificate authority, used for IP addresses. */
export interface CertificateAuthority {
  fingerprint: string;
  /** The certificate in PEM, for Linux, Firefox and the agent's --ca-file. */
  url: string;
  /** The same certificate in DER, a .crt file Windows and macOS install with a double click. */
  certUrl: string;
}

/** An agent package the server hands out (ADR-0056): a DEB, RPM or MSI. */
export interface AgentPackage {
  kind: "deb" | "rpm" | "msi";
  arch: string;
  file: string;
  size: number;
  sha256: string;
  version: string;
  /** From an edge build: not signed. */
  edge?: boolean;
}

export interface AgentDownloads {
  serverUrl: string;
  items: AgentBuild[];
  /** The packages this server carries; empty or absent for a server built without them. */
  packages?: AgentPackage[];
  /** Every address, the public URL first. */
  addresses: ServerAddress[];
  /** The address this console was opened at. */
  current: string;
  certificateAuthority: CertificateAuthority | null;
}

/** A saved RDP credential (ADR-0079). The password is never part of it, in either direction after saving. */
export interface RdpCredential {
  id: string;
  deviceId: string;
  scope: "user" | "device";
  label: string;
  domain: string;
  username: string;
  createdAt: string;
  lastUsedAt: string | null;
  /** A shared credential nobody has used for 180 days: flagged for its managers, never deleted. */
  unused?: boolean;
  /** A Hyper-V host's console may sign in with it (ADR-0104). A credential is never used for a console unless it is marked. */
  allowedForVmConsole?: boolean;
}

/** GET /devices/:id/rdp-credentials: the credentials the caller may choose, and what they may do with the shared one. */
export interface RdpCredentialList {
  credentials: RdpCredential[];
  sharedEnabled?: boolean;
  canManageShared?: boolean;
  canUseShared?: boolean;
}

export interface RdpCredentialInput {
  /** "user" (the default) is the caller's own; "device" is the computer's shared credential. */
  scope?: "user" | "device";
  label: string;
  domain: string;
  username: string;
  password: string;
}

export interface RemoteLaunch {
  grantId: string;
  url: string;
  expiresAt: string;
  kind: RemoteKind;
  deviceId: string;
  /** The session's origin uses the server's own certificate authority (an IP address), which the browser must trust. */
  internalCa?: boolean;
}

// Syslog destinations (ADR-0023, ADR-0060) ---------------------------------------------------------

export type SyslogTransport = "tls" | "tcp" | "udp" | "relp" | "relps";

/** A destination: where it is, what it carries, and how delivery stands. The client key is never returned. */
export interface SyslogDestination {
  id: string;
  name: string;
  /** Set for an organization's own destination; the platform's has none. */
  organizationId?: string;
  enabled: boolean;
  transport: SyslogTransport;
  host: string;
  port: number;
  /** The audit log's facility. */
  facility: number;
  caCert: string;
  clientCert: string;
  clientKeySet: boolean;
  carriesAudit: boolean;
  carriesLogs: boolean;
  /** Device logs: the organizations and sources carried (empty is all), the facility, and whether sensitive fields go. */
  logOrganizations: string[];
  logSources: string[];
  logFacility: number;
  logSensitive: boolean;
  /** A super administrator's approval of an organization's destination on a private address. */
  privateApproved: boolean;
  /** Sent as an audit message's HOSTNAME. */
  hostname: string;
  createdAt: string;
  updatedAt?: string;
  updatedBy?: string;
  status: {
    lastId: number;
    lastSentAt?: string;
    lastError?: string;
    lastErrorAt?: string;
    /** Since when delivery has failed without a success; 15 minutes of it raises the console alert. */
    failingSince?: string;
    backlog: number;
    backlogMore: boolean;
    oldestPendingAt?: string;
    stored: number;
    storedMore: boolean;
    /** Turned off, and still delivering the audit records up to the change that turned it off. */
    stopping: boolean;
    logsLastSentAt?: string;
    /** Where a destination without a position started, and the events it missed that the store no longer held. */
    logsSince?: string;
    gapEvents: number;
    gapAt?: string;
  };
}

export interface SyslogDestinationInput {
  name: string;
  enabled: boolean;
  transport: SyslogTransport;
  host: string;
  port: number;
  facility: number;
  caCert: string;
  clientCert: string;
  clientKey: string;
  carriesAudit: boolean;
  carriesLogs: boolean;
  logOrganizations: string[];
  logSources: string[];
  logFacility: number;
  logSensitive: boolean;
  startFrom: "" | "now" | "beginning";
}

export interface SyslogDestinationTest {
  ok: boolean;
  message: string;
}

/** The server's log settings (ADR-0060): what is set at a scope, and what is in effect there. */
export interface LogSettingsValues {
  retentionDays: number | null;
  mode: "store" | "forward" | null;
  deviceDailyBytes: number | null;
  organizationDailyBytes: number | null;
  /** The whole store's size cap (the platform's only), and an organization's share of the usable disk. */
  maxSizeBytes: number | null;
  sharePercent: number | null;
}

export interface LogSettings {
  set: LogSettingsValues;
  effective: {
    retentionDays: number;
    mode: "store" | "forward";
    deviceDailyBytes: number;
    organizationDailyBytes: number;
    /** 0: no cap. */
    maxSizeBytes: number;
    /** 0: twice its part of all devices. */
    sharePercent: number;
  };
  updatedAt?: string;
  /** Platform only: whether the log store can be used. */
  storeReady?: boolean;
}

/** The log store's room (ADR-0060, Ingest stops before the disk fills). */
export interface LogSpace {
  /** False where the server cannot see the logs disk: only the size cap and the quotas are enforced. */
  measured: boolean;
  totalBytes: number;
  freeBytes: number;
  floorBytes: number;
  storeBytes: number;
  maxBytes: number;
  stopped: boolean;
  reason?: string;
  ballast: "present" | "missing" | "unknown";
  sharePastStart: boolean;
}

export interface LogUsage {
  organizationId: string;
  name: string;
  dayBytes: number;
  totalBytes: number;
  blocks: number;
  effective: LogSettings["effective"];
  /** The store holds logs of it but the main database does not know it (after a restore, say). */
  orphaned?: boolean;
}

// The mail server (ADR-0053) ---------------------------------------------------------------------

/** STARTTLS required, TLS from the first byte, or none (only to a relay on this machine). */
export type MailSecurity = "starttls" | "tls" | "none";
export type MailSignIn = "none" | "password" | "microsoft365";
/** How a Microsoft 365 application proves itself: a client secret, or a certificate with its private key. */
export type MailCredential = "secret" | "certificate";

export interface MailCertificate {
  subject: string;
  /** SHA-1, in hexadecimal, as Entra shows it under Certificates & secrets. */
  thumbprint: string;
  notBefore: string;
  notAfter: string;
}

/** The Entra application a mail server signs in with (ADR-0053, slice 2). Its secret and key are never shown. */
export interface MailApplication {
  tenantId: string;
  clientId: string;
  credential: MailCredential;
  secretSet: boolean;
  certificate?: MailCertificate;
  /** The certificate has ended, or ends within 30 days. */
  certificateWarning?: string;
}

export interface MailServer {
  host: string;
  port: number;
  security: MailSecurity;
  signIn: MailSignIn;
  username: string;
  /** A password is stored; it is never shown. */
  passwordSet: boolean;
  application?: MailApplication;
  fromAddress: string;
  fromName: string;
  updatedAt?: string;
  updatedBy?: string;
}

/** The server's last check of the mail server in force: it connected and signed in, and sent nothing. */
export interface MailCheck {
  at: string;
  ok: boolean;
  message: string;
}

export interface MailServerView {
  /** Where the mail server in force comes from: .env (which wins), the console, or nowhere. */
  inForce: "env" | "console" | "none";
  env?: MailServer;
  console?: MailServer;
  /** What of .env's mail server the patching engine will not take; EasyRMM still sends with it. */
  envProblem?: string;
  /** Why the patching engine is given no mail server: an application signs in to the one in force. */
  engineWithheld?: string;
  /** This server's last check of the mail server in force, absent until one has run since the last change. */
  check?: MailCheck;
  limits: {
    perMinute: number;
    perDay: number;
    updatedAt?: string;
    updatedBy?: string;
    /** The limits on invitations and password emails, which follow the day's limit. */
    account: AccountMailLimits;
  };
  usage: {
    lastMinute: number;
    lastDay: number;
    /** Of the last 24 hours' messages, invitations and password resets. */
    accountLastDay: number;
    /** Where administrators' invitations and password links stop: 90% of the day's limit. Password resets people ask for may use all of it. */
    adminDayLimit: number;
    /** Where other mail stops: 80% of the day's limit. */
    otherDayLimit: number;
  };
}

/** Each is the smaller of a fixed number and a share of the day's limit (ADR-0053). */
export interface AccountMailLimits {
  /** Invitations and password links one administrator may email an hour. */
  adminPerHour: number;
  /** Invitations and password links administrators other than super administrators may email to one organization's accounts a day. */
  organizationPerDay: number;
  /** Password emails, resets people ask for and administrators' links together, to one account: this many at once, */
  accountBurst: number;
  /** then one every this many minutes. */
  accountEveryMinutes: number;
  /** Password resets people ask for, on the whole platform, an hour. */
  resetsPerHour: number;
  /** Password resets people ask for, to one organization's accounts, an hour. No limit a day holds resets. */
  organizationResetsPerHour: number;
}

export interface MailServerInput {
  host: string;
  port: number;
  security: MailSecurity;
  signIn: MailSignIn;
  username: string;
  /** Write-only; empty keeps the stored one while the host, port, security and user name stay the same. */
  password: string;
  fromAddress: string;
  fromName: string;
  /** With signIn microsoft365: the application. */
  tenantId?: string;
  clientId?: string;
  credential?: MailCredential;
  /** Write-only; empty keeps the stored one while the host, port, security, tenant, application and credential stay the same. */
  clientSecret?: string;
  /** PEM; empty keeps the stored one, as the secret. */
  certificate?: string;
  /** PEM, write-only; empty keeps the stored one, as the secret, or the stored key for a renewed certificate. */
  certificateKey?: string;
}

export interface MailServerTestInput {
  to: string;
  /** The form as it stands; absent tests the mail server in force. */
  server?: MailServerInput;
}

export interface MailServerTest {
  ok: boolean;
  message: string;
}

export interface RemoteAccessStatus {
  address: string;
  connected: boolean;
  lastSyncAt?: string;
  lastError?: string;
  lastErrorAt?: string;
  devices: number;
  devicesOnline: number;
}

// Scripts and jobs (ADR-0017) --------------------------------------------------------------------

export type Shell = "powershell" | "pwsh" | "cmd" | "bash" | "sh" | "python3";
/** Where a script can run: everywhere, in one organization, or in one site. */
export type ScriptLevel = "shared" | "organization" | "site";

export interface Script {
  id: string;
  level: ScriptLevel;
  organizationId: string | null;
  organizationName?: string;
  siteId: string | null;
  siteName?: string;
  name: string;
  description: string;
  shell: Shell;
  /** A PowerShell 7 script that may run in Windows PowerShell 5.1 where no usable PowerShell 7 is found (ADR-0064). */
  pwshFallback: boolean;
  /** A script that ships with EasyRMM (ADR-0094): run, starred and scheduled like any other, never changed or deleted. */
  builtin: boolean;
  /** The section it is listed under, one of GET /script-categories; "" for none. */
  category: string;
  /** Only in the response for one script. */
  body?: string;
  sha256: string;
  /** Body size in bytes. */
  size: number;
  timeoutSeconds: number;
  createdAt: string;
  updatedAt: string;
  canEdit: boolean;
  canRun: boolean;
  /** Whether the signed-in person has starred it. */
  favorite: boolean;
}

export interface ScriptInput {
  organizationId: string | null;
  siteId: string | null;
  name: string;
  description: string;
  shell: Shell;
  pwshFallback: boolean;
  body: string;
  timeoutSeconds: number;
  /** One of GET /script-categories, or "" for none. */
  category: string;
}

export type ScriptPatch = Partial<
  Pick<
    ScriptInput,
    | "name"
    | "description"
    | "shell"
    | "pwshFallback"
    | "body"
    | "timeoutSeconds"
    | "category"
  >
>;

export type RunStatus =
  | "queued"
  | "sent"
  | "running"
  | "succeeded"
  | "failed"
  | "timed_out"
  | "canceled"
  | "expired"
  | "lost";

export interface Job {
  id: string;
  /** A library script, or a software action or hardening run with one of EasyRMM's own scripts (ADR-0028, ADR-0051). */
  kind: JobKind;
  /** The software action; null for other jobs. */
  software: SoftwareAction | null;
  /** What a hardening job does; null for other jobs. */
  hardening: HardeningJob | null;
  /** Null once the script is deleted (the job keeps its own copy), and for EasyRMM's own scripts. */
  scriptId: string | null;
  scriptName: string;
  shell: Shell;
  /** The script's fallback setting, copied into the job. */
  pwshFallback: boolean;
  sha256: string;
  timeoutSeconds: number;
  /** When devices that have not picked the job up stop being waited for. */
  expiresAt: string;
  createdBy: string;
  createdAt: string;
  /** A count for every status, over the runs the caller can see. */
  counts: Record<RunStatus, number>;
  total: number;
  finished: boolean;
  /** Only in the response for one job. */
  body?: string;
  runs?: JobRun[];
  /** Only in the response for one job. The values come from GET /jobs/{id}/arguments (ADR-0063). */
  argCount?: number;
  /** Whether the caller may read the values: they hold job.view_sensitive where one of the runs they see is. */
  canViewArguments?: boolean;
  /** The organization, site or group the devices were chosen by; absent for devices chosen one by one. */
  selection?: JobSelection;
  /**
   * Only in the response for one job: whether GET /jobs/{id}/output.zip would hold something, a finished run the caller
   * sees at a site where they hold job.view_sensitive (ADR-0064).
   */
  canDownloadOutput?: boolean;
  canCancel: boolean;
}

export interface JobRun {
  id: string;
  jobId: string;
  deviceId: string;
  deviceName: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
  scriptName: string;
  status: RunStatus;
  createdAt: string;
  expiresAt: string;
  sentAt: string | null;
  deliveries: number;
  startedAt: string | null;
  finishedAt: string | null;
  exitCode: number | null;
  error: string;
  cancelRequested: boolean;
  /** The program the agent started, as it reported it (ADR-0064); null when it reported none, as older agents do. */
  program: RunProgram | null;
  /**
   * Why a queued run is not delivered: "unable" when the device's agent said it cannot run it, "unreported" when the build
   * it runs has not said; "hyperv" while a Hyper-V operation holds the computer (a restart, shutdown or installer waits),
   * and "hyperv_confirm" once such a run was kept back and waits for Run now or Cancel. Absent otherwise.
   */
  held?: "unable" | "unreported" | "hyperv" | "hyperv_confirm";
  /** The job is only in the response for one run. */
  job?: Job;
  /**
   * Only in the response for one run: whether the caller holds job.view_sensitive at its site. The output itself comes
   * from GET /job-runs/{id}/output, each read audited (ADR-0063).
   */
  canViewOutput?: boolean;
  /** Only in the response for one run: whether the caller may remove its output (job.view_sensitive and job.manage at its site). */
  canRemoveOutput?: boolean;
  /** Only with canViewOutput: the size of each stream, and when the output was removed. */
  stdoutBytes?: number;
  stderrBytes?: number;
  outputRemovedAt?: string | null;
  canCancel: boolean;
}

/** One script run on a device (GET /devices/{id}/script-runs): the run, and who started its job. Output sizes only with canViewOutput. */
export interface DeviceScriptRun extends JobRun {
  startedBy: string;
}

/** The program a run started (agentproto.Interpreter). cmd and the Linux shells report the path only. */
export interface RunProgram {
  /** PowerShell only. */
  edition?: "Desktop" | "Core";
  version?: string;
  arch?: "x64" | "arm64" | "x86";
  path: string;
  /** A PowerShell 7 script ran in Windows PowerShell 5.1, as it allows, since no usable PowerShell 7 was found. */
  fallback?: boolean;
}

/** What a run printed (GET /job-runs/{id}/output). */
export interface JobRunOutput {
  stdout: string;
  stderr: string;
  stdoutTruncated: boolean;
  stderrTruncated: boolean;
}

/** The tail of a running script's combined output (GET /job-runs/{id}/live-output). */
export interface JobRunLiveOutput {
  position: number;
  tail: string;
  running: boolean;
}

/** A job's argument values (GET /jobs/{id}/arguments). */
export interface JobArguments {
  args: string[];
}

export type JobKind = "script" | "software" | "hardening" | "maintenance" | "registry_query" | "registry_change" | "eventlog_query" | "linux_firewall";

/** A hardening job (ADR-0051): a check reports and changes nothing; apply and undo change the device, then check. */
export interface HardeningJob {
  mode: "check" | "apply" | "undo";
  /** In the order the script runs them. */
  modules: string[];
  options: HardeningOptions;
}

/** Windows' options without a value; each applies to one module (ADR-0054). */
export type WindowsHardeningSwitch =
  | "portsChecked"
  | "firewallServer"
  | "domainController"
  | "defenderServerRealtime"
  | "smartScreenBlock"
  | "cloudBlockHigh"
  | "lsaUefiLock"
  | "lsaUnaudited"
  | "lockoutExposed"
  | "uacEnable"
  | "uacBuiltinAdmin"
  | "denyUserElevation"
  | "winrmBasicOff"
  | "spoolerOff"
  | "denyLogonRisk"
  | "lastAdminRisk";

export interface HardeningOptions extends Partial<Record<WindowsHardeningSwitch, boolean>> {
  /** Ports and ranges the firewall leaves open besides those in use. */
  allowTcp?: string[];
  allowUdp?: string[];
  /** Addresses and ranges fail2ban never bans. */
  trusted?: string[];
  rootPasswordOff?: boolean;
  passwordOff?: boolean;
  epel?: boolean;
}

/** Asks for a hardening job (POST /jobs/hardening). */
export interface HardeningInput {
  deviceIds: string[];
  /** Absent is Linux. */
  platform?: "linux" | "windows";
  mode: HardeningJob["mode"];
  modules: string[];
  /** Windows: single settings by ID, instead of modules. */
  settings?: string[];
  options: HardeningOptions;
  /** Windows apply and undo: the agreement, and for tier 3 the computer's name typed. */
  confirm?: { agreed: boolean; typed?: string };
  /** Hours to wait for an offline device; 0 is the server's default. */
  waitHours: number;
}

/** A module's state, as the hardening script reports it. */
export type HardeningState =
  | "in_place"
  | "partly"
  | "not_in_place"
  | "not_applicable"
  | "managed_elsewhere"
  | "not_supported"
  | "half_applied"
  | "failed";

/** The computer as the hardening script saw it. */
export interface HardeningPlatform {
  /** os-release's ID and VERSION_ID: "debian", "12". */
  id: string;
  versionId: string;
  family: "debian" | "rhel" | "fedora" | "other" | "windows";
  /** "none", or the kind of container the script ran in ("lxc", "docker", …). */
  container: string;
  /** full: check, apply and undo; check_only: check runs, apply and undo do not; unsupported: neither apply nor undo. */
  support: "full" | "check_only" | "unsupported";
  /** A Windows computer's own facts (ADR-0054). */
  windows?: HardeningWindowsPlatform;
}

/** What a Windows check reads of the computer. */
export interface HardeningWindowsPlatform {
  build: number;
  displayVersion: string;
  edition: string;
  installationType: string;
  role: "workstation" | "member_server" | "standalone_server" | "domain_controller" | "unknown";
  joined: "none" | "domain" | "entra" | "domain_entra" | "unknown";
  /** Null where the enrolments could not be read. */
  mdm: boolean | null;
  /** Who else holds settings on the computer. */
  owners?: {
    groupPolicyRecord: string;
    mdm: boolean;
    defenderForEndpoint: boolean;
    configMgr: boolean;
    dsc: boolean;
    azureMachineConfiguration: boolean;
    tamperProtected: boolean;
  };
  /** Why apply is check only here. */
  checkOnlyReasons?: string[];
  notes?: string[];
}

/** The firewall's ports: left open to TCP and UDP, published by Docker past the input hook, and services enabled but not running. */
export interface HardeningPorts {
  tcp?: string[];
  udp?: string[];
  /** "tcp/8080". */
  docker?: string[];
  /** Unit names, "minidlna.service". */
  unknown?: string[];
}

/** Failed sign-ins in a Windows computer's Security log (ADR-0054, Accounts). */
export interface HardeningExposure {
  /** Failed sign-ins from public addresses, or 10 or more for one account within 15 minutes. */
  exposed: boolean;
  /** The failed sign-ins from public addresses: the accounts tried and the addresses. */
  accounts: string[];
  addresses: string[];
  /** Accounts with 10 or more failed sign-ins within 15 minutes. */
  bursts?: string[];
  /** How far back the log was read; null, with sinceReason, where the oldest record read is dated after the check. */
  since: string | null;
  sinceReason?: string;
}

/** One module as the job that last covered it found it. */
export interface HardeningModule {
  module: string;
  state: HardeningState;
  reason?: string;
  /** What is not in place. */
  missing?: string[];
  /** What apply would change. */
  changes?: string[];
  /** The firewall's only. */
  ports?: HardeningPorts;
  /** Windows' accounts module only. */
  exposure?: HardeningExposure;
  /** Windows: each setting as the check found it (ADR-0054). */
  settings?: HardeningSettingFinding[];
  /** Windows: settings another owner holds. */
  managed?: HardeningManagedSetting[];
  notes?: string[];
  /** Windows: a result that left settings out to stay within its limit. */
  settingsOmitted?: "in_place" | "all";
  /** Windows: a change waits for a restart. */
  restart?: boolean;
  /** Windows' firewall and LSA protection: how far the harvest of the evidence their second step needs has come. */
  harvest?: HardeningHarvest;
  /** What an apply or undo did to the module. */
  outcome?: string;
  outcomeReason?: string;
  /** Windows: the controls the module's settings relate to; never a statement of compliance. */
  related?: HardeningRelated;
  /** Null once the job is deleted. */
  jobId: string | null;
  checkedAt: string;
}

/** What the harvest has collected for a guard (ADR-0054): days covered without a gap against days needed. */
export interface HardeningHarvest {
  key: string;
  state: "collecting" | "ready" | "waiting_restart" | "ended" | "limit";
  needDays: number;
  days: number;
  since?: string;
  gaps?: string[];
  values: number;
  found?: string[];
}

export type HardeningSettingState = "in_place" | "not_in_place" | "managed_elsewhere" | "check_only" | "not_applicable" | "reported" | "unknown";

/** One Windows setting as a check found it. */
export interface HardeningSettingFinding {
  id: string;
  item?: string;
  state: HardeningSettingState;
  value?: string;
  want?: string;
  note?: string;
  reasons?: string[];
  mdm?: { csp: string; config: string; current: string; provider: string };
  /** What an apply or undo did: applied, unchanged, skipped, failed, restored or left. */
  outcome?: string;
  before?: string;
  changedAt?: string;
}

export interface HardeningManagedSetting {
  id: string;
  item?: string;
  owner: string;
  policy: string;
  value: string;
  state: "in_place" | "managed_elsewhere";
}

export interface HardeningRelated {
  sp80053R5: { id: string; title: string }[];
  sp800171R2: string[];
  sp800171R3: string[];
  iso27001: string[];
}

/** Windows' modules and settings with their tiers (GET /hardening/windows/catalog). */
export interface WindowsCatalogModule {
  id: string;
  /** 0 reports only; 1 safe; 2 can break a workflow; 3 can cut access. */
  tier: 0 | 1 | 2 | 3;
  settings: { id: string; what: string; tier: 0 | 1 | 2 | 3; cite: "meets" | "differs" | "not_set"; option?: string }[];
  /** The options without a value the module takes, by the name a request uses. */
  switches: string[];
}

/** A change waiting for the agent's confirmation, or how that ended (ADR-0054, the guard). */
export interface HardeningGuard {
  applyJobId: string;
  settings: string[];
  armedAt: string;
  rollbackAt: string;
  state: "armed" | "confirmed" | "timed_out";
  decidedAt: string | null;
  keepRequestedAt: string | null;
}

export interface HardeningFleetDevice {
  id: string;
  name: string;
  siteName: string;
  groupName: string;
  checkedAt: string | null;
  states: Partial<Record<HardeningState, number>>;
  /** The state of the latest guard, empty without one. */
  guard: "" | HardeningGuard["state"];
}

export interface HardeningFleet {
  devices: HardeningFleetDevice[];
  modules: { module: string; states: Partial<Record<HardeningState, number>> }[];
  truncated: boolean;
}

/** What hardening jobs found on a device (GET /devices/{id}/hardening). */
export interface DeviceHardening {
  /** Platform, jobId and checkedAt are the latest job's; null until one reported. */
  platform: HardeningPlatform | null;
  jobId: string | null;
  checkedAt: string | null;
  /** Each module the device was checked for, in the order the script runs them. */
  modules: HardeningModule[];
  /** The files a Windows computer's related controls come from. */
  controlSources?: { name: string; version: string; date: string; url: string; note?: string }[];
}

export type SoftwareVerb = "install" | "upgrade" | "uninstall";

/** winget and Chocolatey on Windows; "system" is a Linux device's own: apt-get, dnf, yum or zypper. */
export type SoftwareManager = "winget" | "chocolatey" | "system";

export interface SoftwareAction {
  action: SoftwareVerb;
  manager: SoftwareManager;
  package: string;
  /** For installs only; absent takes the newest. */
  version?: string;
}

export interface SoftwareInput extends SoftwareAction {
  deviceIds: string[];
  /** 0 is the server's default (1 hour). */
  timeoutSeconds: number;
  /** 0 is the server's default (24 hours). */
  waitHours: number;
}

export interface JobInput {
  scriptId: string;
  deviceIds: string[];
  args: string[];
  /** 0 keeps the script's timeout. */
  timeoutSeconds: number;
  /** 0 is the server's default (24 hours). */
  waitHours: number;
  /** An organization, a site or a device group in place of deviceIds; confirmCount is the number that will run it. */
  selection?: { kind: "organization" | "site" | "group" | "tag"; id: string; tag?: string };
  confirmCount?: number;
}

// --- Inventory and telemetry (ADR-0018) ----------------------------------------------------

export interface SystemInfo {
  manufacturer: string;
  model: string;
  serial: string;
  biosVendor: string;
  biosVersion: string;
  biosDate: string;
  virtualization: string;
}

export interface Disk {
  name: string;
  model: string;
  serial: string;
  sizeBytes: number;
  kind: "" | "ssd" | "hdd" | "nvme";
  removable: boolean;
  /** The drive's firmware revision, a fact with its state (ADR-0065); absent from agents older than it. */
  firmware?: TextFact;
}

/** A fact as the agent reports it (ADR-0065): read with its value, or why not. */
export interface TextFact {
  state: "read" | "unknown" | "unsupported" | "unavailable";
  reason?: string;
  value?: string;
}

// Disk health (ADR-0065) ---------------------------------------------------------------------------

/** What a disk shows, or a judged fact: unhealthy is sent as its level, warning or failing. */
export type DiskState =
  "healthy" | "warning" | "failing" | "unknown" | "unsupported" | "unavailable";
/** A fact's state: a judged one's, or reported for a fact EasyRMM reads and does not judge. */
export type FactState = DiskState | "reported";

/** A disk's latest reading, whatever it found. */
export interface DiskReading {
  /** The reading's level, or the disk as a whole when it was not read. */
  state: DiskState;
  reason: string;
  detail: string;
  /** By the agent's clock. */
  readAt: string;
  receivedAt: string;
}

/** One fact of a reading: its state, why, and its value when it was read. */
export interface DiskFact {
  name: string;
  state: FactState;
  reason?: string;
  value: number | null;
}

/** One ATA SMART attribute, judged against its threshold when the thresholds were read (else reported). */
export interface DiskAttribute {
  id: number;
  /** Bit 0: pre-fail. */
  flags: number;
  value: number;
  worst: number;
  threshold?: number;
  /** The 48-bit raw value. */
  raw: number;
  preFail: boolean;
  state: FactState;
}

/** One disk as the console shows it (GET /devices/{id}/disks). */
export interface DiskHealth {
  /** The disk's identity; unstable when it comes from its name, for want of a serial. */
  key: string;
  unstable: boolean;
  name: string;
  model: string;
  serial: string;
  /** What to show, and why; detail is a sentence for warning and failing. */
  state: DiskState;
  reason: string;
  detail: string;
  latest: DiskReading;
  /** The last reading that read the drive's verdict; null before one did. */
  judgedLevel: "healthy" | "warning" | "failing" | "unknown" | null;
  judgedAt: string | null;
  /** How many readings since judgedAt could not tell. */
  since: number;
  /** When a report first left the disk out; null while it is listed. */
  missingSince: string | null;
  protocol: "" | "nvme" | "ata";
  route: string;
  /** Facts and attributes are from the latest reading that read the disk, at factsAt. */
  factsAt: string | null;
  facts: DiskFact[];
  attributes: DiskAttribute[];
}

/** A disk's history on one UTC day: the day's worst state, highest temperature and last counts. */
export interface DiskDay {
  day: string;
  state: DiskState;
  temperature: number | null;
  wear: number | null;
  reallocatedSectors: number | null;
  mediaErrors: number | null;
  pendingSectors: number | null;
  uncorrectableSectors: number | null;
  driveErrors: number | null;
  powerOnHours: number | null;
}

/** An open alert on a disk. */
export interface DiskAlert {
  id: string;
  name: string;
  checkName: string;
  severity: AlertSeverity;
  status: AlertStatus;
  detail: string;
  openedAt: string;
}

/** What a row of GET /devices/{id}/hardware-health is about (ADR-0065): a kind's own row (key "") or a thing in it. */
export type HardwareKind = "memory" | "memory_module" | "board" | "battery" | "memory_errors" | "whea" | "sensor" | "raid" | "psu" | "controller" | "diagnostic" | "raid_controller" | "raid_volume" | "raid_drive";

/** One sample of a thing's history (GET /devices/{id}/hardware-health/history): a battery's wear in percent, an error
 * count or a temperature in °C or a fan's RPM. */
export interface HardwarePoint {
  at: string;
  state: FactState;
  metric: number;
}

/** A thing's history, oldest first, and the change from its first number to its latest (0 with fewer than two). */
export interface HardwareTrend {
  kind: HardwareKind;
  key: string;
  days: number;
  points: HardwarePoint[];
  change: number;
}

/**
 * One row of a device's hardware beyond its disks. state is a disk's: healthy, warning, failing, unknown, unsupported,
 * unavailable, or reported for what is shown and not judged; reason says why a state is not a reading. facts hold
 * numbers as {state, value | reason} and text as plain values; the card for each kind knows its names.
 */
export interface HardwareItem {
  kind: HardwareKind;
  key: string;
  label: string;
  state: FactState;
  reason: string;
  detail: string;
  facts: Record<string, unknown>;
  receivedAt: string;
}

/** A disk's panel (GET /devices/{id}/disks/{key}): the disk, its last 30 days newest first, and its open alerts (null
 * when the caller may not view alerts there). */
export interface DiskHealthDetail extends DiskHealth {
  history: DiskDay[];
  alerts: DiskAlert[] | null;
}

export interface NetworkInterface {
  name: string;
  mac: string;
  addresses: string[];
  up: boolean;
  speedMbps: number;
}

export interface Inventory {
  system: SystemInfo;
  cpu: { model: string; sockets: number; cores: number; threads: number };
  memoryBytes: number;
  os: {
    name: string;
    id: string;
    version: string;
    kernel: string;
    timezone: string;
  };
  disks: Disk[];
  interfaces: NetworkInterface[];
  gateways: string[];
  dnsServers: string[];
  packageManager: "" | "windows" | "dpkg" | "rpm" | "apk" | "pacman";
  packageCount: number;
  /**
   * Windows PowerShell and the PowerShell 7 installs the agent found (ADR-0064), Windows PowerShell first, then the one a
   * PowerShell 7 script runs in. Absent from an agent that reports none: a Linux agent, or one too old to report them.
   */
  powerShell?: PowerShellInstall[];
  /** winget and Chocolatey on a Windows computer (ADR-0112). Null from an agent that does not report them. */
  packageManagers?: PackageManagersState | null;
  receivedAt: string;
}

/** A PowerShell the agent found (agentproto.PowerShellInstall). */
export interface PowerShellInstall {
  edition: "Desktop" | "Core";
  version: string;
  arch: "" | "x64" | "arm64" | "x86";
  path: string;
  preview?: boolean;
  /** A Microsoft Store (MSIX) install: reported, never run. */
  store?: boolean;
  /** Whether a script may run in it; otherwise reason says why not. */
  usable: boolean;
  reason?: string;
  /**
   * Not usable, and not passed over for Windows PowerShell 5.1: what it would load, its module folders or configuration,
   * fails the agent's check, or a file of it is open in another program, or it (or the folder installs are in) could not be
   * read or checked. A run moves to another install only where one passes every check; otherwise it fails, and does not
   * fall back to Windows PowerShell 5.1.
   */
  blocked?: boolean;
}

export interface Filesystem {
  mount: string;
  device: string;
  type: string;
  totalBytes: number;
  usedBytes: number;
}

export interface DeviceMetrics {
  at: string;
  cpuPercent: number;
  memoryTotal: number;
  memoryUsed: number;
  swapTotal: number;
  swapUsed: number;
  load1: number;
  load5: number;
  load15: number;
  uptimeSeconds: number;
  processes: number;
  filesystems: Filesystem[];
}

export interface DeviceInventory {
  inventory: Inventory | null;
  metrics: DeviceMetrics | null;
}

export interface Package {
  name: string;
  version: string;
  arch: string;
  /** Windows programs only. */
  publisher?: string;
}

export type MetricsRange = "1h" | "24h" | "7d";

export interface MetricSample {
  at: string;
  cpuPercent: number;
  memoryPercent: number;
  swapPercent: number;
  diskPercent: number;
  load1: number;
}

export interface MetricsHistory {
  range: MetricsRange;
  bucketSeconds: number;
  from: string;
  to: string;
  samples: MetricSample[];
}

export interface SoftwareSummary {
  name: string;
  version: string;
  devices: number;
}

export interface SoftwareSearch {
  items: SoftwareSummary[];
  truncated: boolean;
}

export interface SoftwareDevice {
  deviceId: string;
  deviceName: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
  version: string;
  arch: string;
}

// Monitoring and alerts (ADR-0019) ----------------------------------------------------------------

/** What a policy watches: no check-in, processor, memory or the fullest disk at a percentage, or each disk's health
 * with one of its checks (ADR-0065); battery: a battery's wear in percent; hardware_errors: uncorrected hardware errors;
 * battery_falling, disk_wear_rising, disk_errors_rising: wear or errors that rose over the last days (ADR-0065, slice 6). remote_down: the EasyRMM agent checks in but MeshAgent is not connected;
 * agent_silent: MeshAgent is connected but the EasyRMM agent does not check in; repair_failed: an automatic repair
 * ended with its agent still broken, an alert of no policy (ADR-0069); compliance_fix_failed and compliance_scan_stale
 * are alerts of no policy too (ADR-0078, ADR-0082), as is patching_agent_missing: a device that stays without its
 * EasyPatch agent (ADR-0096), and clock_skew: the server refuses the device's requests because its clock is wrong
 * (ADR-0086, amendment 1); log_cleared: a log was cleared through EasyRMM, naming the record
 * of who did it (ADR-0068). */
export type AlertKind =
  | "offline"
  | "cpu"
  | "memory"
  | "disk"
  | "disk_health"
  | "battery"
  | "hardware_errors"
  | "raid_degraded"
  | "server_hardware"
  | "warranty"
  | "os_support"
  | "battery_falling"
  | "disk_wear_rising"
  | "disk_errors_rising"
  | "remote_down"
  | "agent_silent"
  | "repair_failed"
  | "agent_tamper"
  | "compliance_fix_failed"
  | "compliance_scan_stale"
  | "patching_agent_missing"
  | "clock_skew"
  | "log_cleared"
  | "log";
/** The detections a policy of kind log names (ADR-0060, Detections): the fixed set the server ships. */
export type LogDetection =
  | "log_cleared"
  | "audit_policy_changed"
  | "malware_found"
  | "protection_off"
  | "tamper_blocked"
  | "privileged_group"
  | "failed_signins"
  | "sudo_refused"
  | "account_created"
  | "account_locked"
  | "service_installed";
/** A disk health policy's check: failing (no threshold), errors and pending (a count), wear (a percentage),
 * temperature (°C, or the drive's own limit without a threshold). */
export type DiskCheck =
  "failing" | "errors" | "pending" | "wear" | "temperature";
export type AlertSeverity = "warning" | "critical";
export type AlertStatus = "open" | "acknowledged" | "resolved";
/** subject_gone: a disk missing from the device's hardware reports for 14 days; expired: a log alert with no match for
 * 7 days. */
export type AlertResolution =
  | "cleared"
  | "manual"
  | "not_covered"
  | "policy_off"
  | "policy_changed"
  | "policy_deleted"
  | "subject_gone"
  | "expired"
  | "module_off"
  | "role_removed"
  | "not_applicable"
  | "suppressed"
  | "uninstalled";

/** A device a policy covers whose heartbeat interval makes the policy wait longer than its minutes (ADR-0058). */
export interface SlowDevice {
  deviceId: string;
  name: string;
  siteId: string;
  siteName: string;
  /** Seconds between the device's heartbeats. */
  heartbeatSeconds: number;
  /** How long the policy really waits on the device, in minutes. */
  waitMinutes: number;
}

export interface AlertPolicy {
  id: string;
  /** Which devices it covers: every device, one organization's, or one site's. */
  level: ScriptLevel;
  organizationId: string | null;
  organizationName?: string;
  siteId: string | null;
  siteName?: string;
  name: string;
  description: string;
  kind: AlertKind;
  /** The disk health check, or for a log policy its detection; null for the other kinds. */
  checkName: DiskCheck | LogDetection | null;
  /** Percent for processor, memory and disk; null for offline. For disk health the count, percentage or °C its check
   * takes: null for failing, and for a temperature check that uses each drive's own limit. */
  threshold: number | null;
  minutes: number;
  severity: AlertSeverity;
  enabled: boolean;
  /** Unresolved alerts it has raised on devices the caller can see. */
  activeAlerts: number;
  createdAt: string;
  updatedAt: string;
  canEdit: boolean;
}

export interface AlertPolicyInput {
  organizationId?: string | null;
  siteId?: string | null;
  name: string;
  description: string;
  kind: AlertKind;
  /** Disk health and log policies only. */
  checkName?: DiskCheck | LogDetection | null;
  threshold: number | null;
  minutes: number;
  severity: AlertSeverity;
  enabled: boolean;
}

/** An alert kind someone suppressed on a device (GET /alerts/suppressions). */
export interface AlertSuppression {
  id: string;
  deviceId: string;
  deviceName: string;
  kind: string;
  subject: string;
  subjectLabel?: string;
  reason: string;
  createdBy: string;
  createdAt: string;
  /** The caller may allow it again. */
  canManage: boolean;
}

/** One policy's condition on one device. */
export interface AlertEntry {
  id: string;
  policyId: string | null;
  /** Null once the device was removed or moved to another organization; the names are then as they were. */
  deviceId: string | null;
  deviceName: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
  name: string;
  kind: AlertKind;
  /** The disk health check, or for a log alert its detection; null for the other kinds. */
  checkName: DiskCheck | LogDetection | null;
  threshold: number | null;
  minutes: number;
  severity: AlertSeverity;
  status: AlertStatus;
  /** For disk health: the disk's identity, its name in words ("PhysicalDrive1 · Samsung SSD 870 EVO 1TB") and what holds
   * ("Pending sectors 8, uncorrectable sectors 0"). Empty for the other kinds. */
  subject: string;
  subjectLabel: string;
  detail: string;
  /** The value that raised it and the latest: percent, or minutes without a check-in; for disk health the count,
   * percentage or °C its check watches, 1 for failing. */
  value: number;
  lastValue: number;
  openedAt: string;
  acknowledgedAt: string | null;
  acknowledgedBy?: string;
  resolvedAt: string | null;
  resolvedBy?: string;
  resolution?: AlertResolution;
  canManage: boolean;
  /** The repairs tried on the device since the alert opened; set when one alert is read, for remote access alerts
   * (ADR-0069). */
  repairs?: AlertRepair[];
}

/** A repair tried on a device while an alert was open. */
export interface AlertRepair {
  target: RepairTarget;
  trigger: RepairTrigger;
  state: RepairState;
  startedAt: string;
  endedAt: string | null;
  error: string;
  steps: { step: RepairStepName; state: RepairStepState; error?: string }[];
}

/** The measurement a processor, memory or disk use alert watches, around its window (GET /alerts/{id}/metrics): from
 * the policy's minutes before it opened until it resolved or now, with some time either side. */
export interface AlertMetrics {
  metric: "cpu" | "memory" | "disk";
  threshold: number | null;
  from: string;
  to: string;
  bucketSeconds: number;
  /** The window starts later than the alert's: earlier measurements are no longer kept. */
  trimmed: boolean;
  samples: { at: string; value: number }[];
}

/** Active alerts on one device (GET /alerts/devices), for the alerts tree. */
export interface DeviceAlertCount {
  deviceId: string;
  organizationId: string;
  siteId: string;
  groupId: string | null;
  active: number;
  critical: number;
}

/** A device the caller recently opened a remote session on (GET /devices/recent-connections). */
export interface RecentConnection {
  device: Device;
  kind: RemoteKind;
  at: string;
}

export interface AlertSummary {
  active: number;
  critical: number;
  warning: number;
  acknowledged: number;
  devices: number;
}

// --- Reports (ADR-0029) --------------------------------------------------------------------

export type ReportName =
  | "device-counts"
  | "lifecycle"
  | "devices"
  | "software"
  | "health"
  | "alerts"
  | "security"
  | "compliance"
  | "disks"
  | "contacts"
  | "patch-compliance"
  | "patch-installations";

export interface ReportColumn {
  key: string;
  /** Names the unit when there is one: "Memory (GiB)". */
  label: string;
  type: "text" | "number" | "percent" | "time" | "bool";
}

export type ReportValue = string | number | boolean | null;

export interface Report {
  name: ReportName;
  title: string;
  columns: ReportColumn[];
  /** The first rows only (1,000); the CSV has them all. */
  rows: ReportValue[][];
  /** Every row of the report, up to 100,000. */
  total: number;
  /** The report has more than 100,000 rows. */
  truncated: boolean;
  generatedAt: string;
}

// ---------------------------------------------------------------------------------------------
// EasyPatch, the patching engine in this deployment (ADR-0038, ADR-0046)
// ---------------------------------------------------------------------------------------------

/** The patching engine EasyRMM calls on this server. The deployment sets it up; Settings only shows it. */
export interface EasyPatchConnection {
  /** False only when the deployment has no patching engine. */
  configured: boolean;
  url: string;
  caCert: string;
  serverVersion: string;
  publicUrl: string;
  checkedAt?: string;
  lastError?: string;
  lastErrorAt?: string;
}

export interface EasyPatchOrganization {
  id: string;
  name: string;
  isActive: boolean;
  siteCount: number;
  endpointCount: number;
}

export interface EasyPatchOrganizationLink {
  organizationId: string;
  organizationName: string;
  easyPatchId: string;
  easyPatchName: string;
  linkedAt: string;
  linkedBy?: string;
  /** EasyRMM installs the EasyPatch agent on the organization's devices that have none (ADR-0031). */
  autoInstall: boolean;
  devices: { linked: number; unlinked: number; pending: number };
}

export interface EasyPatchOrganizations {
  easyPatch: EasyPatchOrganization[];
  links: EasyPatchOrganizationLink[];
  /** Why EasyPatch's organizations could not be read. */
  error?: string;
}

/** How keeping the patching engine in step with EasyRMM goes (ADR-0040). */
export interface PatchingSync {
  /** When the last pass ended. */
  at?: string;
  /** What the last pass could not do; the next one tries again. */
  problems: string[];
  /** Deleted organizations and sites the engine has yet to archive. */
  archiving: number;
  /** EasyPatch agents being removed. */
  removing: number;
}

/** Patching stopped for a device: its EasyPatch agent removed, and none installed again. */
export interface PatchingStop {
  at: string;
  by?: string;
}

/** EasyRMM removing a device's EasyPatch agent. */
export interface AgentRemoval {
  reason: "opted_out" | "moved" | "deleted";
  state: "pending" | "uninstalling";
  requestedAt: string;
  error?: string;
}

/** Whether EasyRMM patches a device: linked to its EasyPatch endpoint, refused (with a reason), being checked, or no EasyPatch agent. */
export type PatchLink = "linked" | "unlinked" | "pending" | "none";

export interface EasyPatchDeviceLink {
  deviceId: string;
  deviceName: string;
  organizationName: string;
  state: PatchLink;
  reason?: string;
  endpointId?: string;
  checkedAt?: string;
}

export interface PatchStatus {
  /** False only when the deployment has no patching engine. */
  configured: boolean;
}

export type ComplianceStatus =
  | "Compliant"
  | "MissingUpdates"
  | "FailedUpdates"
  | "RebootRequired"
  | "ScanStale"
  | "NeverScanned";

/** Where EasyRMM's agent is with installing the EasyPatch agent (ADR-0031). */
export type AgentInstallState = "waiting" | "sent" | "succeeded" | "failed";

export interface AgentInstall {
  state: AgentInstallState;
  /** Started by the organization's automatic installs rather than by someone. */
  automatic: boolean;
  requestedBy?: string;
  requestedAt: string;
  attempts: number;
  sentAt?: string;
  finishedAt?: string;
  error?: string;
  /** Why a waiting install has not been sent, such as an agent too old to install. */
  note?: string;
}

/** An EasyPatch endpoint as its lists summarise it. */
export interface PatchEndpoint {
  id: string;
  hostname: string;
  organizationId: string;
  organizationName: string;
  siteName: string;
  status: string;
  operatingSystem: string;
  platform: string;
  agentVersion: string;
  agentOutdated: boolean;
  isOnline: boolean;
  lastCheckInAt: string | null;
  lastScanAt: string | null;
  complianceStatus: ComplianceStatus;
  missingRequiredCount: number;
  missingTotalCount: number;
  missingDeferredCount: number;
  failedCount: number;
  rebootPending: boolean;
  knownExploitedMissingCount: number;
  currentActivity: string;
}

export interface PatchFleetDevice {
  deviceId: string;
  name: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
  platform: Platform;
  link: PatchLink;
  reason?: string;
  /** The caller may scan and install here (patch.manage). */
  canManage: boolean;
  endpoint?: PatchEndpoint;
  checkedAt?: string;
  /** The EasyPatch agent's install, when one was asked for. */
  install?: AgentInstall;
  /** Patching is stopped for the device. */
  stopped?: PatchingStop;
  /** EasyRMM is removing the device's EasyPatch agent. */
  removal?: AgentRemoval;
}

export interface PatchFleet {
  devices: PatchFleetDevice[];
  /**
   * EasyPatch endpoints of organizations the caller sees whole that no EasyRMM device is linked to; only without site,
   * group, status or name filters.
   */
  unmatched: PatchUnmatchedEndpoint[];
  truncated: boolean;
  /** EasyPatch organizations that could not be read, with why. */
  errors: string[];
}

/** An EasyPatch endpoint with no EasyRMM device; organizationId and organizationName are EasyRMM's. */
export interface PatchUnmatchedEndpoint extends PatchEndpoint {
  /** The caller may remove it (device.retire in its organization; ADR-0050). */
  canRemove: boolean;
  /** Its agent is being asked to uninstall itself. */
  removal?: AgentRemoval;
}

/** One update across the devices in a scope (Patching → Updates). */
export interface PatchFleetUpdate {
  updateGuid: string;
  title: string;
  kbNumber: string;
  category: string;
  msrcSeverity: string;
  releaseDate: string | null;
  sizeBytes: number | null;
  missingCount: number;
  failedCount: number;
  installedCount: number;
  /** Installed and waiting for a restart. */
  pendingRebootCount: number;
  excludedCount: number;
  package: {
    name: string;
    version: string;
    installedVersion: string;
    repository: string;
    advisories: string[] | null;
  } | null;
  cveCount: number;
  knownExploited: boolean;
  reofferedCount: number;
  onHold: boolean;
}

/** A CVE an update fixes; kev: in CISA's Known Exploited Vulnerabilities catalog. */
export interface PatchVulnerability {
  cveId: string;
  title: string;
  severity: string;
  cvssBase: number | null;
  msrcExploited: boolean;
  kev: boolean;
  kevDateAdded: string | null;
  kevDueDate: string | null;
  kevRansomware: boolean;
  kevName: string;
}

/** An update EasyPatch does not install automatically: in one organization (EasyRMM's), or in every one. */
export interface PatchHold {
  id: string;
  updateGuid: string;
  title: string;
  kbNumber: string;
  organizationId: string | null;
  organizationName: string;
  /** Automatic: EasyPatch's rollout guard, after installs failed. */
  source: "Automatic" | "Manual" | string;
  reason: string;
  failedEndpoints: number | null;
  attemptedEndpoints: number | null;
  createdAt: string;
  createdBy: string;
  releasedAt: string | null;
  releasedBy: string;
  canRelease: boolean;
}

export interface PatchUpdateView {
  summary: PatchFleetUpdate;
  description: string;
  supportUrl: string;
  kbNumbers: string[];
  products: string[];
  msClassification: string;
  rebootLikely: boolean;
  supersededUpdateGuids: string[];
  vulnerabilities: PatchVulnerability[];
  holds: PatchHold[];
  /** May install or remove updates somewhere; each device says where. */
  canManage: boolean;
  /** May hold it: patch.configure in an organization, or everywhere. */
  canHold: boolean;
  /** The organizations it can be held in, by name. */
  holdIn: { id: string; name: string }[];
  /** May hold it in every organization (super administrators). */
  canHoldEverywhere: boolean;
}

/** A device, or an EasyPatch endpoint without one (deviceId null), that reports an update. */
export interface PatchUpdateDevice {
  endpointId: string;
  hostname: string;
  deviceId: string | null;
  deviceName: string;
  organizationName: string;
  siteName: string;
  platform: string;
  isOnline: boolean;
  state: PatchUpdateState;
  isRequired: boolean;
  isExcluded: boolean;
  failedAttempts: number;
  errorCode: string;
  errorMessage: string;
  stateChangedAt: string;
  canManage: boolean;
}

export interface PatchEndpointDetail {
  summary: PatchEndpoint;
  serialNumber: string;
  lastScanAttemptAt: string | null;
  lastScanError: string;
  rebootReasons: string[] | null;
  rebootPendingSince: string | null;
  installedCount: number;
  pendingRebootUpdateCount: number;
  complianceEvaluatedAt: string | null;
  /** The job the endpoint is working on, if any. */
  activeJob: PatchJob | null;
  /** What the agent can do: PATCH_AGENT_CAN. */
  agentCapabilities: string[] | null;
  /** Signed-in sessions, and those with the EasyPatch tray, at the latest check-in; null until the agent reports them. */
  signedInUsers: number | null;
  trayConnectedSessions: number | null;
  /** The endpoint has its own policy layer. */
  hasOwnPolicy: boolean;
  agentUpdate: PatchAgentUpdate | null;
  /** What a pending restart is for; null when none is. */
  restart: PatchRestartDetails | null;
  /** Windows Update is broken on the device: a service it needs is disabled or missing (`services`), or a scan or install failed with an error that names a broken component (`error`). Null when nothing is known to be wrong. */
  windowsUpdateHealth: { cause: "services" | "error"; detail: string } | null;
  /** How the agent applied the policy's Windows Update settings (Windows only). */
  windowsUpdatePolicy: {
    groups:
      | {
          group: string;
          state: string;
          message: string;
          appliedAt: string | null;
          conflictingValues: string[] | null;
        }[]
      | null;
    mdmUpdatePoliciesPresent: boolean;
  } | null;
}

/** What EasyPatch agents report they can do. */
export const PATCH_AGENT_CAN = {
  notifyUser: "notify-user",
  uninstallUpdates: "uninstall-updates",
  tray: "tray",
  restart: "restart",
  repairWindowsUpdate: "repair-windows-update",
} as const;

/** Whether the agent can update itself, and to what. */
export interface PatchAgentUpdate {
  supported: boolean;
  /** The "Agent updates" policy is Automatic. */
  automaticUpdates: boolean;
  /** The newer signed package an update would install; empty with a code and message saying why not. */
  availableVersion: string;
  code: string;
  message: string;
  packageFormat: string;
}

export interface PatchRestartDetails {
  updates:
    | {
        updateGuid: string | null;
        title: string;
        kbNumbers: string[] | null;
        source: string;
        installedAt: string | null;
      }[]
    | null;
  /** Pending Windows servicing packages that name no KB. */
  servicingPackages: string[] | null;
  /** The first 25 file operations Windows has queued. */
  fileOperations: { action: string; path: string }[] | null;
  fileOperationCount: number;
  /** The agent reports what Windows has queued (Windows agent 1.5.3 and later). */
  detailsSupported: boolean;
}

/** A recurring restart. "HH:mm" in the policy's time zone; days 0 (Sunday) to 6. */
export interface PatchRestartSchedule {
  enabled: boolean;
  days: number[] | null;
  time: string;
  /** OnlyIfPending or Always. */
  condition: string;
  /** Immediate, Countdown, PromptWithDeadline or PromptNoDeadline. */
  mode: string;
  countdownMinutes: number;
  deadlineMinutes: number;
  expiryMinutes: number;
}

/** Windows Update's own settings that EasyPatch manages; a null group is not managed. */
export interface PatchWindowsUpdate {
  automaticUpdates: {
    mode: string;
    scheduledInstallDay: number;
    scheduledInstallHour: number;
  } | null;
  featureUpdates: {
    deferDays: number | null;
    targetProductVersion: string;
    targetReleaseVersion: string;
  } | null;
  qualityUpdates: { deferDays: number | null; disablePause: boolean } | null;
  restartBehavior: {
    noAutoRestartWithSignedInUsers: boolean;
    activeHoursStart: number | null;
    activeHoursEnd: number | null;
  } | null;
}

/** An endpoint's effective EasyPatch policy, with the layer each value comes from. */
export interface PatchPolicy {
  autoInstallEnabled: boolean;
  /** 0 is Sunday. */
  maintenanceDays: number[] | null;
  /** "HH:mm" in timeZone. */
  maintenanceStart: string | null;
  maintenanceDurationMinutes: number | null;
  timeZone: string;
  scanIntervalMinutes: number;
  allowedCategories: string[] | null;
  includeOptional: boolean;
  installDelayDays: number;
  securityInstallDelayDays: number;
  checkInIntervalSeconds: number;
  inventoryIntervalMinutes: number;
  jitterPercent: number;
  excludedKbs: string[] | null;
  acceptEulas: boolean;
  scanStaleAfterHours: number;
  maxConcurrentInstallsPerSite: number;
  trayIconEnabled: boolean;
  installNotificationsEnabled: boolean;
  agentAutoUpdateEnabled: boolean;
  knownExploitedSkipsDelay: boolean;
  /** Hours before the maintenance window that Windows agents download updates; 0 is off. */
  preDownloadHours: number;
  /** How many more times an automatic install tries an update that failed. */
  maxInstallRetries: number;
  /** An automatic install that ends needing a restart queues one. */
  restartAfterInstall: boolean;
  restartSchedule: PatchRestartSchedule | null;
  windowsUpdate: PatchWindowsUpdate | null;
  windowsUpdateValues:
    { group: string; path: string; name: string; value: string }[] | null;
  applicationUpdates: {
    enabled: boolean;
    approvedApps: string[] | null;
  } | null;
  /** The layer that set each value (Global, Organization, Site, Tag or Endpoint), keyed by its name; EasyPatch writes the keys in PascalCase. */
  sources: Record<string, string> | null;
  /** The tag whose policy set a value. */
  sourceTags: Record<string, string> | null;
}

/** The levels of an EasyPatch policy. */
export type PolicyLevel =
  "default" | "organization" | "site" | "device" | "tag";

type WindowsUpdateGroups = {
  [K in keyof PatchWindowsUpdate]: NonNullable<PatchWindowsUpdate[K]>;
};

/** One group of Windows Update settings at one level: not managed leaves Windows alone, even when a level above manages it. */
export interface PatchGroupSetting<T> {
  managed: boolean;
  value: T | null;
}

/** One level's own policy: null inherits. The window, the restart schedule, application updates and each Windows Update group are set as a whole. */
export interface PatchPolicyLayer {
  checkInIntervalSeconds: number | null;
  scanIntervalMinutes: number | null;
  inventoryIntervalMinutes: number | null;
  jitterPercent: number | null;
  allowedCategories: string[] | null;
  includeOptional: boolean | null;
  /** Added to the levels' above: a level cannot lift what it inherits. */
  excludedKbs: string[] | null;
  acceptEulas: boolean | null;
  autoInstallEnabled: boolean | null;
  /** Set means this level has a window; an empty list is no window. */
  maintenanceDays: number[] | null;
  maintenanceStart: string | null;
  maintenanceDurationMinutes: number | null;
  preDownloadHours: number | null;
  maxInstallRetries: number | null;
  restartAfterInstall: boolean | null;
  installDelayDays: number | null;
  securityInstallDelayDays: number | null;
  knownExploitedSkipsDelay: boolean | null;
  scanStaleAfterHours: number | null;
  maxConcurrentInstallsPerSite: number | null;
  trayIconEnabled: boolean | null;
  installNotificationsEnabled: boolean | null;
  agentAutoUpdateEnabled: boolean | null;
  restartSchedule: PatchRestartSchedule | null;
  windowsUpdate:
    | {
        [K in keyof WindowsUpdateGroups]: PatchGroupSetting<
          WindowsUpdateGroups[K]
        > | null;
      }
    | null;
  applicationUpdates: {
    enabled: boolean;
    approvedApps: string[] | null;
  } | null;
}

/** A level's policy for the editor: its own values and what it inherits, already resolved by the server. */
export interface PatchPolicyView {
  level: PolicyLevel;
  name: string;
  own: PatchPolicyLayer;
  hasOwn: boolean;
  updatedAt?: string;
  /** Every value set. */
  inherited: PatchPolicyLayer;
  /** The level each inherited value comes from ("Default policy", "Organization", "Site", "Tag Ring 1", "EasyPatch's defaults"), keyed by its field. */
  inheritedFrom: Record<string, string>;
  /** The time zone of the window and the restart schedule; empty when each device's own applies. */
  timeZone?: string;
  /** False for a device that is not a Windows computer. */
  windows: boolean;
  canEdit: boolean;
  organizationId?: string;
}

export type TagColor =
  "gray" | "blue" | "green" | "amber" | "red" | "purple" | "teal" | "pink";

/** An EasyPatch tag. Counts are 0 for someone who does not see every organization. */
export interface PatchTag {
  id: string;
  name: string;
  color: TagColor;
  description: string | null;
  /** The highest priority's policy applies last and wins. */
  priority: number;
  endpointCount: number;
  siteCount: number;
  organizationCount: number;
  hasPolicy: boolean;
  createdAt: string;
}

/** One day of compliance, added up over the organizations a report covers. */
export interface PatchTrendPoint {
  /** 2006-01-02 */
  date: string;
  totalEndpoints: number;
  compliant: number;
  missingUpdates: number;
  failedUpdates: number;
  rebootRequired: number;
  scanStale: number;
  neverScanned: number;
  offline: number;
  missingRequiredUpdates: number;
  compliancePercent: number;
}

export interface PatchTrend {
  points: PatchTrendPoint[];
  /** The organizations the caller sees whole, which the trend adds up. */
  organizations: number;
}

export type PatchDeliveryStatus = "Pending" | "Sending" | "Sent" | "Failed";

export interface PatchMonthlyReport {
  id: string;
  organizationId: string;
  organizationName: string;
  /** The month's first day and last (today for a report of the month so far), as 2006-01-02. */
  periodStart: string;
  periodEnd: string;
  monthToDate: boolean;
  scheduled: boolean;
  generatedAt: string;
  generatedBy?: string;
  fileName: string;
  sizeBytes: number;
  deliveryStatus?: PatchDeliveryStatus | "";
  recipients: string[];
  sentAt?: string | null;
  lastError?: string;
  canManage: boolean;
}

export interface PatchMonthlyReportList {
  items: PatchMonthlyReport[];
  /** There are older reports than the list holds. */
  capped: boolean;
  /** The organizations the caller may make reports of. */
  canGenerate: string[];
}

/** Whether the patching engine can email reports: withheld says why not while a Microsoft 365 application signs in. */
export interface PatchReportsMail {
  withheld?: string;
}

export interface PatchReportSchedule {
  organizationId: string;
  organizationName: string;
  enabled: boolean;
  recipients: string[];
  /** 1 to 28: the day the month before's report is made and emailed. */
  dayOfMonth: number;
  includeEndpointList: boolean;
  /** In the organization's time zone, as 2006-01-02. */
  nextReportDate?: string | null;
  nextReportPeriod?: string | null;
  timeZone: string;
  canEdit: boolean;
}

/** EasyPatch's server settings as Settings → Patching → Server shows them. */
export interface PatchServerSettings {
  globalMaxConcurrentInstalls: number;
  jobDefaultExpiryHours: number;
  runningJobTimeoutHours: number;
  waitingForRebootExpiryDays: number;
  deliveryLeaseMinutes: number;
  maxDeliveryAttempts: number;
  offlineThresholdMinutes: number;
  credentialLifetimeDays: number;
  credentialRotateBeforeDays: number;
  retentionEventsDays: number;
  retentionAuditDays: number;
  retentionJobsDays: number;
  retentionScansDays: number;
  retentionHistoryDays: number;
  retentionReportsMonths: number;
  vulnerabilityFeedsEnabled: boolean;
  /** The "Prepared by" line of monthly reports; null leaves it out. */
  reportBrandName: string | null;
  rolloutGuardEnabled: boolean;
  rolloutGuardMinFailedEndpoints: number;
  rolloutGuardFailurePercent: number;
  rolloutGuardWindowDays: number;
}

/** A vulnerability feed EasyPatch's worker downloads: kev, msrc or debian. */
export interface PatchVulnerabilityFeed {
  name: string;
  lastAttemptAt?: string | null;
  lastSuccessAt?: string | null;
  lastError?: string;
  version?: string;
  itemCount: number;
}

export interface PatchSettingsView {
  settings: PatchServerSettings;
  feeds: PatchVulnerabilityFeed[];
  version: string;
  /** Only super administrators change them. */
  canEdit: boolean;
}

/** An operating system build's end of servicing, matched by product, edition group and build. Dates are 2006-01-02. */
export interface PatchLifecycleInput {
  product: string;
  editionGroup: string;
  buildNumber: number;
  versionLabel: string;
  endOfServicing: string;
  esuEndDate: string | null;
  notes: string | null;
}

export interface PatchLifecycleEntry extends PatchLifecycleInput {
  id: string;
}

export interface PatchLifecycleList {
  items: PatchLifecycleEntry[];
  /** Only super administrators change it. */
  canEdit: boolean;
}

/** An EasyPatch agent package, with where to download it. */
export interface PatchAgentPackage {
  fileName: string;
  version: string;
  architecture: string;
  sizeBytes: number;
  sha256: string;
  isLatest: boolean;
  /** msi, deb, rpm or pkg. */
  format: string;
  releaseKeyId?: string;
  signatureProblem?: string;
  url: string;
}

/** An entry of EasyPatch's own audit log. */
export interface PatchAuditEntry {
  id: number;
  createdAt: string;
  /** An EasyRMM user's name (via easyrmm), an EasyPatch user or API token (easypatch), or EasyPatch itself (system). */
  actor: string;
  via: "easyrmm" | "easypatch" | "system";
  action: string;
  targetType?: string;
  targetId?: string;
  organizationId?: string;
  organizationName?: string;
  deviceId?: string;
  deviceName?: string;
  /** JSON, as EasyPatch recorded it. */
  details?: string;
  ipAddress?: string;
}

export interface PatchAuditPage {
  items: PatchAuditEntry[];
  page: number;
  pageSize: number;
  totalCount: number;
  /** Includes the entries of no organization, for those who audit everywhere. */
  everything: boolean;
}

// EasyPatch's alerts, alert rules and notification channels.

export type PatchAlertSeverity = "Critical" | "Warning" | "Info";
export type PatchAlertStatus = "Open" | "Acknowledged" | "Resolved";
export type PatchAlertRuleKind =
  | "EndpointOffline"
  | "InstallFailed"
  | "SecurityUpdateMissing"
  | "ScanStale"
  | "RestartPending"
  | "OsUnsupported"
  | "KnownExploitedMissing"
  | "UpdateHeld";

export interface PatchAlert {
  id: string;
  ruleId: string | null;
  ruleName: string | null;
  ruleType: PatchAlertRuleKind;
  severity: PatchAlertSeverity;
  status: PatchAlertStatus;
  title: string;
  details: string | null;
  /** EasyRMM's organization. */
  organizationId: string;
  organizationName: string;
  /** The EasyRMM device, when the endpoint is one; none for an organization's alert. */
  deviceId?: string;
  deviceName?: string;
  /** EasyPatch's name for the endpoint, which an endpoint with no EasyRMM device has only. */
  hostname: string | null;
  openedAt: string;
  lastSeenAt: string;
  resolvedAt: string | null;
  acknowledgedAt: string | null;
  acknowledgedBy: string | null;
  canAcknowledge: boolean;
}

export interface PatchAlertList {
  items: PatchAlert[];
  /** More match than were listed. */
  capped: boolean;
}

/** Unresolved alerts: open leaves out the acknowledged; the severities count both. */
export interface PatchAlertCounts {
  open: number;
  acknowledged: number;
  critical: number;
  warning: number;
  info: number;
  capped: boolean;
}

export interface PatchAlertRuleType {
  type: PatchAlertRuleKind;
  thresholdUnit: "hours" | "days" | null;
  thresholdMin: number | null;
  thresholdMax: number | null;
  thresholdDefault: number | null;
  /** Looks at devices one by one, so it can be limited to a tag. */
  supportsTag: boolean;
}

export interface PatchAlertRuleInput {
  name: string;
  type: PatchAlertRuleKind;
  enabled: boolean;
  severity: PatchAlertSeverity;
  threshold: number | null;
  /** EasyRMM's organization; none covers every one. */
  organizationId: string | null;
  tagId: string | null;
  channelIds: string[];
  notifyOnResolve: boolean;
  /** 0 never reminds. */
  renotifyHours: number;
}

export interface PatchAlertRule extends PatchAlertRuleInput {
  id: string;
  thresholdUnit: string | null;
  organizationName?: string;
  /** Covers an EasyPatch organization EasyRMM does not link. */
  unlinkedOrganization?: boolean;
  tagName?: string;
  unresolvedAlerts: number;
  updatedAt: string;
}

export interface PatchChannelRef {
  id: string;
  name: string;
  type: "Email" | "Webhook";
  enabled: boolean;
}

export interface PatchAlertRuleList {
  items: PatchAlertRule[];
  types: PatchAlertRuleType[];
  channels: PatchChannelRef[];
}

export type PatchWebhookFormat = "Generic" | "Slack" | "Teams";
/** A message to a notification channel; the worker retries one that failed until its attempts run out. */
export type PatchNotificationStatus = "Pending" | "Sent" | "Failed";

export interface PatchChannel {
  id: string;
  name: string;
  type: "Email" | "Webhook";
  enabled: boolean;
  emailRecipients: string[];
  webhookFormat: PatchWebhookFormat | null;
  /** EasyPatch never gives a webhook's address back, only its host. */
  webhookHost: string | null;
  hasSigningSecret: boolean;
  createdAt: string;
  updatedAt: string;
  lastDelivery: {
    status: PatchNotificationStatus;
    createdAt: string;
    lastError: string | null;
  } | null;
}

export interface PatchChannelInput {
  name: string;
  type: "Email" | "Webhook";
  enabled: boolean;
  emailRecipients: string[];
  webhookFormat: PatchWebhookFormat | null;
  /** None on a change keeps the stored address. */
  webhookUrl: string | null;
}

export interface PatchChannelSaved {
  channel: PatchChannel;
  /** A generic webhook's signing key, shown this once. */
  signingSecret: string | null;
}

export interface PatchDelivery {
  id: string;
  channelId: string;
  channelName: string;
  kind: "AlertsOpened" | "AlertsResolved" | "AlertsReminder" | "Test";
  subject: string;
  status: PatchNotificationStatus;
  attempts: number;
  lastError: string | null;
  createdAt: string;
  nextAttemptAt: string;
  sentAt: string | null;
}

export interface PatchDeliveryPage {
  items: PatchDelivery[];
  page: number;
  pageSize: number;
  totalCount: number;
}

export interface PatchNotifications {
  channels: PatchChannel[];
  /**
   * The mail server email channels send through: EasyRMM's, given to EasyPatch at start and after every change. problem says why
   * EasyRMM could not give it, after several tries in a row, which removed the engine's.
   */
  mail: {
    host: string;
    port: number;
    security: string;
    fromAddress: string;
    fromName: string;
    problem?: string;
    /** Why the engine is given no mail server although EasyRMM has one: a Microsoft 365 application signs in to it (ADR-0053). */
    withheld?: string;
  };
  allowPrivateNetworkWebhooks: boolean;
}

export interface PatchTagList {
  items: PatchTag[];
  canManage: boolean;
}

export interface PatchTagRef {
  id: string;
  name: string;
  color: TagColor;
  /** "Site" or "Organization" for a device's tag it has through them. */
  inheritedFrom?: string;
}

export interface PatchAssignedTags {
  tags: PatchTagRef[];
  canAssign: boolean;
}

/** What installing on a device would do, from its last scan; the agent scans again before installing. */
export interface PatchInstallPreview {
  /** AllEligible or Selected. */
  mode: string;
  items: {
    updateGuid: string;
    title: string;
    kbNumber: string;
    category: string;
    sizeBytes: number | null;
    rebootBehavior: number | null;
    state: string;
  }[];
  /** Updates left out, with EasyPatch's reason code. */
  skipped: {
    updateGuid: string;
    title: string;
    kbNumber: string;
    category: string;
    reason: string;
  }[];
  totalSizeBytes: number;
  rebootLikelyCount: number;
  warnings: string[];
  filter: { categories: string[] | null; includeOptional: boolean } | null;
  lastScanAt: string | null;
}

/** A message EasyPatch can show to the users of a Windows computer: there is no free text. */
export interface PatchMessagePreset {
  preset: string;
  title: string;
  /** "{time}" stands for the restart time when needsRestartTime. */
  body: string;
  needsRestartTime: boolean;
}

export interface DevicePatching {
  deviceId: string;
  link: PatchLink;
  reason?: string;
  checkedAt?: string;
  canManage: boolean;
  endpoint?: PatchEndpointDetail;
  policy?: PatchPolicy;
  /** The EasyPatch agent's install, when one was asked for. */
  install?: AgentInstall;
  /** Patching is stopped for the device. */
  stopped?: PatchingStop;
  /** EasyRMM is removing the device's EasyPatch agent. */
  removal?: AgentRemoval;
  /** Why EasyPatch could not be read just now. */
  error?: string;
}

export type PatchUpdateState =
  | "Missing"
  | "Failed"
  | "PendingVerification"
  | "PendingReboot"
  | "Installed"
  | "Superseded"
  | "NotApplicable"
  | "Excluded"
  | "Reoffered";

export interface PatchUpdate {
  updateGuid: string;
  title: string;
  kbNumber: string;
  kbNumbers: string[] | null;
  category: string;
  msrcSeverity: string;
  releaseDate: string | null;
  sizeBytes: number | null;
  rebootLikely: boolean;
  supportUrl: string;
  state: PatchUpdateState;
  isRequired: boolean;
  isExcluded: boolean;
  firstDetectedAt: string;
  stateChangedAt: string;
  installedAt: string | null;
  failedAttempts: number;
  errorCode: string;
  errorMessage: string;
  activeJob: {
    jobId: string;
    jobStatus: string;
    itemStatus: string;
    downloadPercent: number | null;
    installPercent: number | null;
    jobType: string;
  } | null;
  package: {
    name: string;
    version: string;
    installedVersion: string;
    repository: string;
    advisories: string[] | null;
  } | null;
  deferredUntil: string | null;
  cveIds: string[] | null;
  knownExploited: boolean;
  /** CISA's date for fixing an exploited vulnerability (YYYY-MM-DD). */
  kevDueDate: string;
  holdReason: string;
}

export interface PatchHistoryEntry {
  id: number;
  updateGuid: string | null;
  title: string;
  kbNumber: string;
  operation: string;
  resultCode: number;
  result: string;
  hResult: string;
  errorDescription: string;
  date: string;
}

export interface PatchPage<T> {
  items: T[];
  page: number;
  pageSize: number;
  totalCount: number;
}

export interface PatchJob {
  id: string;
  endpointId: string;
  hostname: string;
  type: string;
  status: string;
  trigger: string;
  requestedBy: string;
  createdAt: string;
  startedAt: string | null;
  completedAt: string | null;
  expiresAt: string;
  progressPercent: number | null;
  phase: string;
  progressMessage: string;
  errorCode: string;
  errorMessage: string;
  rebootRequired: boolean;
  timedOut: boolean;
  cancelRequested: boolean;
  itemCount: number;
  succeededCount: number;
  failedCount: number;
}

/** A job with the EasyRMM device it runs on, from the patching job list. */
export interface PatchJobView extends PatchJob {
  deviceId: string;
  deviceName: string;
  canManage: boolean;
}

export interface PatchJobItem {
  updateGuid: string;
  title: string;
  kbNumber: string;
  category: string;
  status: string;
  skipReason: string;
  resultCode: number | null;
  errorCode: string;
  errorMessage: string;
  rebootRequired: boolean;
  downloadPercent: number | null;
  installPercent: number | null;
  startedAt: string | null;
  completedAt: string | null;
}

/** The newest jobs that match, at most 200; `capped` when older ones were left out. */
export interface PatchJobList {
  items: PatchJobView[];
  capped: boolean;
}

export interface PatchJobDetail {
  summary: PatchJob;
  installMode: string;
  notBefore: string | null;
  deliveredAt: string | null;
  acknowledgedAt: string | null;
  lastProgressAt: string | null;
  /** How many times the job was handed to the agent. */
  deliveryCount: number;
  /** The job this one runs again. */
  retryOfJobId: string | null;
  cancelRequestedAt: string | null;
  items: PatchJobItem[];
  events: {
    id: number;
    type: string;
    severity: string;
    message: string;
    createdAt: string;
  }[];
  deviceId: string;
  deviceName: string;
  canManage: boolean;
  /** On an install asked to restart the device afterwards: the choice, and what became of it. */
  restartAfter?: PatchRestartAfter | null;
  /** On a restart EasyRMM asked for after an install: the install job's id. */
  restartFor?: string | null;
  /** The device the job ran on, as EasyRMM and the patching engine know it. */
  device: PatchJobDevice;
  /** How EasyRMM started the job, from its audit log; null when it did not, or the record is gone. */
  origin: PatchJobOrigin | null;
}

/** What the engine knows of a job's updates on its device (GET /patching/jobs/{id}/facts), read once, apart from the job. */
export interface PatchJobFacts {
  /** By update GUID; an update absent is no longer listed for the device. */
  updateFacts: Record<string, PatchJobUpdateFacts>;
  /** Why updateFacts could not be read, when they could not. */
  updateFactsError: string | null;
}

/** The device a job ran on. */
export interface PatchJobDevice {
  organizationName: string;
  siteName: string;
  platform: Platform;
  /** The operating system as EasyRMM's agent reported it; "" when none did. */
  os: string;
  /** The EasyRMM agent's version; null without one. */
  agentVersion: string | null;
  /** The device as the patching engine knows it; null when the engine could not be read. */
  endpoint: {
    hostname: string;
    operatingSystem: string;
    osBuild: string;
    /** Supported, ExtendedSecurityUpdates, Unsupported or Unknown. */
    osSupportStatus: string;
    /** The EasyPatch agent's version. */
    agentVersion: string;
    agentOutdated: boolean;
    online: boolean;
    lastCheckInAt: string | null;
    rebootPending: boolean;
  } | null;
}

/** How EasyRMM started a job: the audit record that names it. */
export interface PatchJobOrigin {
  /** patch.install, patch.scan, patch.restart, patch.retry, patch.remove_update... */
  action: string;
  /** Who asked, by email; EasyRMM's component when `system`. */
  by: string;
  system: boolean;
  at: string;
  /** The organization or site of the Patch all the job was part of, and the request its devices' jobs share. */
  patchAll: string | null;
  requestId: string | null;
  /** What an install was asked for: "all eligible", "all available", or how many updates were chosen. */
  updates: string | null;
  featureUpgrades: boolean | null;
  scheduledAt: string | null;
}

/** What the patching engine knows of one of a job's updates on its device. */
export interface PatchJobUpdateFacts {
  kbNumbers: string[];
  msrcSeverity: string;
  sizeBytes: number | null;
  releaseDate: string | null;
  cveIds: string[];
  knownExploited: boolean;
  /** CISA's date for fixing it (YYYY-MM-DD), when it is known exploited. */
  kevDueDate: string;
  supportUrl: string;
  /** The update's state on the device now. */
  state: PatchUpdateState;
  package: {
    name: string;
    version: string;
    installedVersion: string;
    repository: string;
    advisories: string[];
  } | null;
}

/** A restart asked for with an install, and what became of it. */
export interface PatchRestartAfter {
  /** OnlyIfPending: if the updates need it; Always: when done. */
  condition: RestartCondition;
  mode: RestartMode;
  countdownMinutes: number | null;
  deadlineMinutes: number | null;
  expiresAfterMinutes: number | null;
  /** waiting: for the install to end; done: the restart was asked for; skipped: no restart (message says why); failed: the engine refused it. */
  state: "waiting" | "done" | "skipped" | "failed";
  message: string;
  /** The restart EasyRMM asked for once the install ended. */
  restartJobId: string | null;
  /** A restart asked for while the install waited for one to go on. */
  midwayJobId: string | null;
  /** A server ticked by name. */
  server: boolean;
  /** Who asked, by email; "" when unknown. */
  requestedBy: string;
  requestedAt: string;
}

/**
 * The devices an action reaches: chosen devices, or every device of an organization (or one of its sites) the caller
 * may patch, optionally narrowed to some platforms.
 */
export interface PatchTargets {
  deviceIds?: string[];
  all?: boolean;
  organizationId?: string;
  siteId?: string;
  /** Device platforms to include; every platform when absent. */
  platforms?: Platform[];
}

/** Why a device of an organization or site is left out of an action on all of it. */
export type PatchScopeSkip =
  "not_permitted" | "stopped" | "no_agent" | "not_linked" | "platform";

/** An organization, or one of its sites, as an action on all of it would reach it. */
export interface PatchScope {
  organizationId: string;
  organizationName: string;
  siteId: string | null;
  /** "" without a site. */
  siteName: string;
  /** Devices the action reaches: linked to an EasyPatch agent, patching not stopped, and the caller may patch them. */
  devices: number;
  /** Of those, how many of each platform (counts above 0, Windows first). */
  byPlatform: { platform: Platform; count: number }[];
  /** Devices left out, and why (counts above 0). Devices the caller may not see are not counted at all. */
  skipped: { reason: PatchScopeSkip; count: number }[];
  /** The caller may install and restart here. */
  canManage: boolean;
}

/** What installing every available update would do across devices (POST /patching/install/plan). */
export interface PatchAvailablePlan {
  /** Devices with at least one update to install, and how many updates in all. */
  devices: number;
  updates: number;
  /** Devices with nothing to install. */
  upToDate: number;
  categories: { category: string; count: number }[];
  /** Feature upgrades found: installed only when asked for. */
  features: number;
  /** Updates left out because they are excluded on the device; `devices` lists the first 50. */
  excluded: {
    count: number;
    devices: { deviceId: string; deviceName: string; count: number }[];
  };
  /** Left out: on hold. */
  held: number;
  /** Left out: application updates the policy does not approve. */
  notApproved: number;
  /** Still in their rollout delay: included unless skipDelayed was asked for. */
  deferred: number;
  /** Devices whose updates could not be read. */
  errors: { deviceId: string; deviceName: string; message: string }[];
  scope?: PatchScope;
}

export type RestartCondition = "OnlyIfPending" | "Always";

/** A restart asked for with an install: each device restarts once its install has finished. */
export interface AfterInstallRestart {
  condition: RestartCondition;
  mode?: RestartMode;
  countdownMinutes?: number;
  deadlineMinutes?: number;
  expiresAfterMinutes?: number;
}

export interface PatchActionInput extends PatchTargets {
  updateIds?: string[];
  scheduledAt?: string;
  /** policy (the default): what each device's policy allows; available: every update the engine reports, but those left out. */
  updates?: "policy" | "available";
  /** With available: feature upgrades too. */
  features?: boolean;
  /** With available: leave out the updates still in the policy's rollout delay. */
  skipDelayed?: boolean;
  restart?: AfterInstallRestart;
  /** Servers ticked by name: only these restart after the install; other servers install but do not restart. */
  confirmServers?: string[];
}

export interface PatchActionResult {
  succeeded: number;
  failed: number;
  /** Devices with nothing to install: no job, and no failure. */
  upToDate?: number;
  /**
   * Each device's outcome. jobIds lists its jobs when there are several (more updates than one install takes), jobId
   * being the last.
   */
  results: {
    deviceId: string;
    deviceName: string;
    ok: boolean;
    jobId?: string;
    jobIds?: string[];
    upToDate?: boolean;
    message?: string;
  }[];
  /** On all of an organization or site: the scope as it was when the request ran. */
  scope?: PatchScope;
  /**
   * On all of an organization or site: each batch sent to the patching engine. error says why it was not taken;
   * unknown, that the engine did not answer, so whether it took the batch is not known.
   */
  batches?: {
    devices: number;
    sent: number;
    error?: string;
    unknown?: boolean;
  }[];
  /** Devices that restart once their install has finished. */
  restartAfter?: number;
}

/** Where a link from EasyPatch opens the console; `notice` says why it is not the page the link named. */
export interface EasyPatchLanding {
  path: string;
  notice?: string;
}

/** What a restart would do to one device. */
export interface RestartCheck {
  deviceId: string;
  deviceName: string;
  /** It would restart; otherwise `reason` says why not. */
  restart: boolean;
  reason?: string;
  /** A server: it restarts only when confirmed by name. */
  server: boolean;
  online: boolean;
}

export interface RestartPlan {
  devices: RestartCheck[];
  /** On all of an organization or site. */
  scope?: PatchScope;
}

/** How a restart treats the people signed in. */
export type RestartMode =
  "Countdown" | "PromptWithDeadline" | "PromptNoDeadline" | "Immediate";

export interface RestartInput extends PatchTargets {
  mode?: RestartMode;
  /** OnlyIfPending (the default): only if a restart is still pending when the job runs; Always: whatever the device reports. */
  condition?: RestartCondition;
  /** Countdown: 1 to 60 minutes. */
  countdownMinutes?: number;
  /** PromptWithDeadline: 15 minutes to 7 days. */
  deadlineMinutes?: number;
  /** How long a restart waits for an offline device: 15 minutes to 24 hours (EasyPatch's default is two hours). */
  expiresAfterMinutes?: number;
  scheduledAt?: string;
  /**
   * The servers the person ticked. With chosen devices, any server not listed stops the whole request; with all of an
   * organization or site, servers not listed are left out.
   */
  confirmServers?: string[];
}

/** An identity provider for single sign-on (ADR-0034). The client secret is never returned. */
export interface SsoProvider {
  id: string;
  name: string;
  issuer: string;
  clientId: string;
  allowedDomains: string[];
  trustEmail: boolean;
  trustMfa: boolean;
  enabled: boolean;
  /** Set up by the deployment (Authentik in this deployment, ADR-0044): shown, but not changed or removed here. */
  managed: boolean;
  createdAt: string;
  updatedAt: string;
  /** The provider's state at each console name (ADR-0061); empty for a deployment with one name. */
  names: SsoName[];
}

/** One console name's redirect URI at a provider, and whether a sign-in completed there. */
export interface SsoName {
  origin: string;
  /** Exactly what to register at the provider. */
  redirectUri: string;
  confirmed: boolean;
  confirmedAt?: string;
}

/** Creates or changes a provider; an empty clientSecret keeps the stored one. */
export interface SsoProviderInput {
  name: string;
  issuer: string;
  clientId: string;
  clientSecret: string;
  allowedDomains: string[];
  trustEmail: boolean;
  trustMfa: boolean;
  enabled: boolean;
}

export interface SsoSettings {
  /** What administrators register with every provider. */
  redirectUri: string;
  providers: SsoProvider[];
}

/** An enabled provider on the sign-in page. */
export interface SsoButton {
  id: string;
  name: string;
  /** Begins the sign-in, at the public URL. */
  startUrl: string;
  protocol?: "oidc" | "saml";
}

/** Gives people in an identity provider's group a role; every role but super_admin is held in an organization. */
export interface SamlGroupRule {
  group: string;
  role: Role;
  organizationId?: string;
}

export interface SamlAttributeMapping {
  email: string;
  name: string;
  groups: string;
}

/** A SAML 2.0 identity provider for single sign-on. */
/** One SAML provider's state at one console name (ADR-0061). */
export interface SamlNameStatus {
  origin: string;
  /** What to register at the provider for this name. */
  entityId: string;
  acsUrl: string;
  confirmed: boolean;
  confirmedAt?: string;
}

export interface SamlProvider {
  id: string;
  name: string;
  metadataUrl: string;
  entityId: string;
  ssoUrl: string;
  sloUrl: string;
  certificate: string;
  attributeMapping: SamlAttributeMapping;
  groupMapping: SamlGroupRule[];
  allowedDomains: string[];
  jitProvisioning: boolean;
  requireSso: boolean;
  trustMfa: boolean;
  enabled: boolean;
  createdAt: string;
  updatedAt: string;
  /** Each console name's entity ID and assertion consumer URL; one entry unless the console has moved. */
  names?: SamlNameStatus[];
}

export type SamlProviderInput = Omit<SamlProvider, "id" | "createdAt" | "updatedAt" | "names">;

export interface SamlSettings {
  /** EasyRMM's SAML entity ID, which is also where its metadata is. */
  entityId: string;
  acsUrl: string;
  metadataUrl: string;
  providers: SamlProvider[];
}

export interface SamlIdpMetadata {
  entityId: string;
  ssoUrl: string;
  sloUrl: string;
  certificate: string;
}

export interface SamlTestResult {
  ok: boolean;
  checks: { name: string; ok: boolean; detail: string }[];
}

/** A provider account linked to the signed-in user. */
export interface LinkedIdentity {
  providerId: string;
  providerName: string;
  email: string;
  createdAt: string;
  lastUsedAt?: string | null;
}

/** One record of an agent's log (ADR-0069): the EasyRMM agent's own, or lines it read from the EasyPatch agent's log or MeshAgent's. */
export interface AgentLogRecord {
  /** The cursor: it rises with the order records were stored in. */
  id: number;
  time: string;
  receivedAt: string;
  source: AgentLogSource;
  level: AgentLogLevel;
  message: string;
  attrs: Record<string, string>;
}

export type AgentLogSource = "agent" | "easypatch" | "meshagent";
export type AgentLogLevel = "debug" | "info" | "warn" | "error";

/** A read of a device's agent logs, oldest record first. */
export interface AgentLogPage {
  items: AgentLogRecord[];
  /** More records exist beyond these, in the direction asked. */
  more: boolean;
  /** The verbose mode in force: set on the device, or on its group. */
  verbose: {
    until: string;
    scope: "device" | "group";
    groupId?: string;
  } | null;
  retentionDays: number;
  /** The device's agent reported recently. */
  online: boolean;
}

// ---------------------------------------------------------------------------------------------
// Defender exclusions and the hash list of everything installed (ADR-0070)
// ---------------------------------------------------------------------------------------------

export type DefenderState =
  | "effective"
  | "present_not_effective"
  | "not_locked"
  | "refused"
  | "unavailable"
  | "not_applicable"
  | "not_needed";
export type DefenderKindName = "path" | "process" | "asr" | "cfa";

export interface DefenderReport {
  state: DefenderState;
  reason?: string;
  kinds: { kind: DefenderKindName; state: DefenderState; reason?: string }[];
  folders: { path: string; listed: boolean; ours: boolean; reason?: string }[];
  method?: string;
  agentVersion?: string;
  /** The EasyPatch agent's own report, which the EasyRMM agent forwards (ADR-0070 slice B). */
  easypatch?: DefenderReport;
}

export type InstalledStatus =
  "match" | "mismatch" | "not_current" | "no_expected";

export interface ExpectedHash {
  source: "server" | "meshcentral" | "patching";
  version: string;
  md5: string;
  sha256: string;
  computedAt: string;
  stale: boolean;
}

export interface InstalledFileView {
  program: string;
  name: string;
  size: number;
  md5: string;
  sha256: string;
  status: InstalledStatus;
  expected?: ExpectedHash;
}

export interface DeviceDefender {
  defender: DefenderReport | null;
  defenderAt: string | null;
  installed: {
    source: string;
    observedAt: string | null;
    agentVersion: string;
    meshAgentVersion?: string;
    patchAgentVersion?: string;
    files: InstalledFileView[];
    missing: { program: string; name: string; expected: ExpectedHash }[];
    patchNote?: string;
  } | null;
}

export interface AgentFileEntry {
  id: string;
  source: "server" | "meshcentral" | "patching";
  name: string;
  platform: string;
  arch: string;
  version: string;
  size: number;
  md5: string;
  sha256: string;
  signer?: string;
  computedAt: string;
  stale: boolean;
  staleReason?: string;
}

export interface AgentFiles {
  entries: AgentFileEntry[];
  canRefresh: boolean;
}

/** One Windows module's toggle at an organization or a site (ADR-0073). */
export interface WindowsModuleSetting {
  module: string;
  label: string;
  /** What applies here: the site's override, else the organization's, else on. */
  enabled: boolean;
  /** The row at this level; null when none, so the level inherits. */
  override: boolean | null;
}

/** What a session can step up with (ADR-0055), and until when it is stepped up. */
export interface StepUpStatus {
  validUntil: string | null;
  methods: ("totp" | "webauthn" | "oidc")[];
  /** The identity provider, when methods includes oidc. */
  provider?: string;
}

/** One role a device reported, and the module it offers (ADR-0073). */
export interface DeviceRole {
  name: string;
  state: string;
  version?: string;
  module: string;
  label: string;
  /** The module is on for the device's site. */
  enabled: boolean;
}

/** A device's detected roles; `known` is false until the agent has reported. */
export interface DeviceRoles {
  known: boolean;
  reportedAt: string | null;
  roles: DeviceRole[];
}

/** What starting a Windows module action answers: the run to follow. */
export interface WinmodRun {
  jobId: string;
  runId: string;
  action: string;
  status: RunStatus;
  expiresAt: string;
}

/** A module action's run and, once it reported, its typed result. */
export interface WinmodResult {
  runId: string;
  deviceId: string;
  action: string;
  version: number;
  status: RunStatus;
  error?: string;
  finishedAt: string | null;
  ok?: boolean;
  data?: unknown;
  failure?: { code: string; message: string } | null;
}

/** `defender.status`'s data: switches are null where the computer does not say. */
export interface DefenderStatus {
  antivirusEnabled: boolean | null;
  antispywareEnabled: boolean | null;
  realTimeProtectionEnabled: boolean | null;
  behaviorMonitorEnabled: boolean | null;
  ioavProtectionEnabled: boolean | null;
  onAccessProtectionEnabled: boolean | null;
  nisEnabled: boolean | null;
  tamperProtected: boolean | null;
  runningMode: string;
  computerState: number | null;
  engineVersion: string;
  productVersion: string;
  serviceVersion: string;
  signatureVersion: string;
  signatureUpdatedAt: string | null;
  signatureAgeDays: number | null;
  quickScanAgeDays: number | null;
  fullScanAgeDays: number | null;
}

// NTP module (ADR-0086): the device's timezone, Windows Time service and NTP configuration.

export interface NtpTimezone {
  id: string;
  displayName: string;
  standardName: string;
  utcOffset: string;
  daylightName: string;
  supportsDst: boolean;
  isDst: boolean;
}

export interface NtpServiceInfo {
  state: string;
  source: string;
  lastSync: string | null;
  lastSyncError: string | null;
  /** The measured offset from the source in milliseconds; absent from an older agent script, null when none is reported. */
  offsetMs?: number | null;
  stratum?: number | null;
}

export interface NtpConfig {
  ntpServer: string;
  type: string;
}

export interface NtpPeer {
  name: string;
  state: string;
  lastSync: string | null;
  pollInterval: number;
}

export interface NtpStatus {
  timezone: NtpTimezone;
  service: NtpServiceInfo;
  config: NtpConfig;
  peers: NtpPeer[];
  /** Absent from an older agent script. */
  domain?: NtpDomain;
  systemTimeUtc: string;
}

/** Where the computer stands in a domain: a member takes its time from the domain, and only the PDC emulator is
 * meant to use an outside source. */
export interface NtpDomain {
  joined: boolean;
  /** Win32_ComputerSystem.DomainRole: 0-1 standalone, 2-3 member, 4-5 domain controller. */
  role: number;
  isPdc: boolean;
}

// Server roles (ADR-0076): the DNS Server and DHCP Server modules' typed results.

/** `dns.status`'s data; only `serviceState` is filled in where the DNS service is not running. */
export interface DnsStatus {
  serviceState: string;
  zoneCount: number;
  adIntegratedCount: number;
  recursionEnabled: boolean | null;
  forwarders: string[];
  listenAddresses: string[];
  scavengingHours: number | null;
  /** Null from an older agent script. */
  useRootHint?: boolean | null;
  scavengingOn?: boolean | null;
  refreshHours?: number | null;
  noRefreshHours?: number | null;
  /** Zones found transferring to any server, which gives anyone the whole zone. */
  transferAnyZones: string[];
}

export interface DnsZone {
  name: string;
  type: string;
  adIntegrated: boolean;
  replicationScope: string;
  dynamicUpdate: string;
  reverse: boolean;
  paused: boolean;
  shutdown: boolean;
  signed: boolean;
  agingEnabled: boolean;
  /** Why the row is incomplete; empty or missing (older agent script) when the zone was read in full. */
  note?: string;
}

/** dns.zone_get: the zone and its transfer settings (the cmdlet's names). */
export interface DnsZoneDetail extends DnsZone {
  secondaryServers: string[];
  notifyServers: string[];
  transfer: string;
  notify: string;
  zoneFile: string;
}

export interface DnsZoneList {
  zones: DnsZone[];
  truncated: boolean;
}

export interface DnsRecord {
  name: string;
  type: string;
  ttl: number;
  /** The canonical data text the change actions take back: "preference host" for MX, "priority weight port host" for SRV. */
  data: string;
  timestamp: string | null;
  static: boolean;
}

export interface DnsRecordList {
  total: number;
  offset: number;
  next: number | null;
  records: DnsRecord[];
}

/** What a module change answers: how many objects it changed. */
export interface WinmodDone {
  count: number;
}

export interface DhcpStatus {
  serviceState: string;
  domainJoined: boolean | null;
  authorized: boolean | null;
  conflictDetectionAttempts: number | null;
  bindings: { interface: string; address: string; enabled: boolean }[];
  scopeCount: number;
  activeScopeCount: number;
}

export interface DhcpScope {
  scopeId: string;
  name: string;
  description: string;
  state: string;
  startRange: string;
  endRange: string;
  subnetMask: string;
  leaseDurationSeconds: number;
  free: number;
  inUse: number;
  percentageInUse: number;
}

/** One failover relationship, read only (dhcp.failover_list). Percent and role depend on the mode. */
export interface DhcpFailover {
  name: string;
  mode: string;
  state: string;
  primaryServer: string;
  secondaryServer: string;
  partnerServer: string;
  serverRole: string;
  loadBalancePercent: number | null;
  reservePercent: number | null;
  maxClientLeadMinutes: number | null;
  autoStateTransition: boolean;
  authenticated: boolean;
  scopeIds: string[];
}

export interface DhcpScopeList {
  scopes: DhcpScope[];
  truncated: boolean;
}

export interface DhcpReservation {
  ipAddress: string;
  clientId: string;
  name: string;
  description: string;
}

export interface DhcpOption {
  optionId: number;
  name: string;
  value: string[];
}

export interface DhcpLease {
  ipAddress: string;
  clientId: string;
  hostName: string;
  state: string;
  expires: string | null;
}

export interface DhcpLeaseList {
  total: number;
  offset: number;
  next: number | null;
  leases: DhcpLease[];
}

/** Windows Backup (ADR-0077). `windows_backup.status`'s data. */
export interface BackupTarget {
  kind: "volume" | "disk" | "network";
  freeBytes: number | null;
  totalBytes: number | null;
  online: boolean;
}

export interface BackupJob {
  type: string;
  state: string;
  startTime: string | null;
  endTime: string | null;
  percent: number | null;
  hresult: number | null;
  detailedHResult: number | null;
}

export interface BackupStatus {
  installed: boolean;
  configured: boolean;
  running: boolean;
  nextRun: string | null;
  lastSuccess: string | null;
  lastFailure: string | null;
  lastResultHR: number | null;
  lastSuccessAgeDays: number | null;
  versionCount: number | null;
  oldestVersion: string | null;
  newestVersion: string | null;
  schedule: string[];
  systemState: boolean;
  bareMetal: boolean;
  volumeCount: number;
  fileSpecCount: number;
  vssFull: boolean;
  targets: BackupTarget[];
  job: BackupJob | null;
}

/** One backup event: when, what and the error code; never the event's text (ADR-0077 section 6). */
export interface BackupEvent {
  /** "wsb" (Windows Server Backup's log) or "file_history". */
  product: "wsb" | "file_history";
  id: number;
  at: string;
  /** Windows' level: 1 critical, 2 error, 3 warning, 4 information. */
  level: number;
  hresult: number | null;
}

/** windows_backup.events: the events of the last week, newest first. */
export interface BackupEvents {
  workstation: boolean;
  windowDays: number;
  wsbAvailable: boolean;
  fileHistoryAvailable: boolean;
  events: BackupEvent[];
}

export interface BackupSensitive {
  targets: { path: string; label: string; kind: string }[];
  include: string[];
  exclude: string[];
}

export interface BackupVersion {
  id: string;
  time: string | null;
  sizeBytes: number | null;
  kinds: string[];
}

export interface BackupDisk {
  number: number | null;
  id: string;
  name: string;
  sizeBytes: number | null;
  online: boolean;
  hasData: boolean;
  volumes: { label: string; sizeBytes: number | null; freeBytes: number | null }[];
}

export interface BackupJobs {
  running: boolean;
  jobs: BackupJob[];
}

export interface BackupPrunePreview {
  total: number;
  sets: { id: string; time: string | null }[];
}

/** The organization and site Backup cards. */
export interface BackupFleetDevice {
  deviceId: string;
  siteId: string;
  name: string;
  state: "ok" | "stale" | "failed" | "overdue" | "not_configured" | "not_installed" | "no_data";
  lastSuccess: string | null;
  lastFailure: string | null;
  openAlerts: number;
}

export interface BackupFleet {
  enabled: boolean;
  counts: {
    backedUp: number;
    stale: number;
    failed: number;
    overdue: number;
    notConfigured: number;
    notInstalled: number;
    noData: number;
  };
  devices: BackupFleetDevice[];
}

/** Quick Assist (ADR-0080): a link a technician gives a user. The token is shown once, when the link is made. */
export interface QuickAssistLink {
  id: string;
  organizationId: string;
  siteId: string | null;
  kind: "one_time" | "permanent";
  name: string;
  note: string;
  state: "active" | "used" | "expired" | "revoked";
  paused: boolean;
  /** Made while only test links were allowed: only its maker accepts a session from it. */
  test: boolean;
  expiresAt: string | null;
  createdAt: string;
  usedAt: string | null;
  lastUsedAt: string | null;
  downloadCount: number;
  /** A permanent link nobody has used for 90 days; it is revoked at 180. */
  stale: boolean;
  /** The remote engine the link asks for; null uses the organization's or the platform's default (ADR-0095). */
  engine?: "meshagent" | "direct" | null;
}

export interface NewQuickAssistLink {
  link: QuickAssistLink;
  token: string;
  path: string;
}

export type QuickAssistState = "requested" | "active" | "declined" | "ended" | "lost";

/** One run of the runner on one computer. The session code is never part of it. */
export interface QuickAssistSession {
  id: string;
  linkId: string;
  linkName: string;
  organizationId: string;
  deviceId: string | null;
  deviceName: string;
  platform: string;
  state: QuickAssistState;
  elevated: boolean;
  test: boolean;
  requestedAt: string;
  acceptedBy: string | null;
  acceptedAt: string | null;
  endedAt: string | null;
  endReason: string;
  lastSeenAt: string;
  cleanup: "none" | "verified" | "residue" | "unconfirmed";
  sourceIp: string;
  disconnected: boolean;
  /** The session's MeshAgent was connected and is not now. */
  meshDisconnected?: boolean;
  /** When the session reaches its maximum length. */
  expiresAt: string;
  /** The session was extended once; it cannot be again. */
  extended: boolean;
  lastActivityAt: string;
  /** Times of the steps of the session's start (allowed, enrolled, accepted, runnerTold, ..., consoleReady). A missing step has not happened. */
  steps?: Record<string, string>;
  /** The remote-control engine: "meshagent" or "direct" (ADR-0095). */
  engine?: "meshagent" | "direct";
  /** Why the engine is not the one that was chosen, when the runner fell back. */
  engineNote?: string;
  /** Present only for a session that began at the Instant Support portal: who the break-fix caller said they are — a first and last name only (ADR-0145). Absent for a normal Quick Assist session. */
  requester?: { first: string; last: string };
  /** The session's code is issued by the technician, not shown by the caller (ADR-0145): the tech reads the code out, the caller types it. A per-session snapshot taken at enrolment. */
  codeFromTech?: boolean;
  /** Tech-issued-code mode only: the technician has issued a code and the request is waiting for the caller to type it. */
  awaitingCode?: boolean;
}

/**
 * The Instant Support portal: a standing public page break-fix clients are sent to, to start remote support without a
 * technician making a link first. It serves the same run-once Quick Assist program. One page for the whole server.
 * Requests from it belong to no organization; they appear in the Requests group on the Quick Assist page.
 */
export interface SupportPortalSettings {
  enabled: boolean;
  /** Shown large on the public page; at most 60 characters. */
  headline: string;
  /** Shown under the headline; at most 300 characters. */
  message: string;
  /** The absolute public URL of the /support page; read-only. */
  url: string;
}

/** The limits of Quick Assist (ADR-0080), set in Settings > General. */
export interface QuickAssistLimits {
  idleMinutes: number;
  maxSessionHours: number;
  retentionDays: number;
  bucketBurst: number;
  bucketRefillMinutes: number;
  waitingCap: number;
  permanentLinkCap: number;
}

/** The state of one volume's recovery-key escrow (ADR-0081). No key, ciphertext or fingerprint is ever shown. */
export type EscrowState =
  | "missing"
  | "pending"
  | "verified"
  | "stale"
  | "conflict"
  /** A LUKS volume only a passphrase unlocks, or LUKS1: the agent cannot escrow it (ADR-0081, slice 3). */
  | "cannot_escrow"
  /** A LUKS volume Clevis or a distribution's own scheme manages: never rewritten. */
  | "managed_elsewhere"
  /** The organization has not turned LUKS escrow on. */
  | "escrow_off"
  /** A Windows volume BitLocker is not on: the enable action can turn it on (ADR-0081, slice 4). */
  | "not_encrypted";

export interface EscrowProtector {
  id: string;
  state: EscrowState;
  verifiedAt?: string;
  updatedAt?: string;
  /** The key was read and will be replaced by a new, verified one (ADR-0081 section 5). */
  rotationDue?: boolean;
  rotationDueAt?: string;
}

export interface EscrowVolume {
  id: string;
  /** "bitlocker" or "luks". */
  kind: "bitlocker" | "luks";
  /** Why a LUKS volume cannot be escrowed, in words. */
  reason?: string;
  mount: string;
  status: string;
  /** BitLocker's encryption method in words, and whether its protection is "on" or "off" (suspended). */
  method?: string;
  protection?: "on" | "off";
  state: EscrowState;
  protectors: EscrowProtector[];
  reportedAt: string;
}

/** One volume of the fleet encryption report (ADR-0081, amended 2026-12-12). No key is ever part of it. */
export interface FleetVolume {
  deviceId: string;
  deviceName: string;
  organizationId: string;
  siteId: string;
  volumeId: string;
  kind: "bitlocker" | "luks";
  mount: string;
  status: string;
  method?: string;
  protection?: "on" | "off";
  /** BitLocker's protector types in words, or a LUKS volume's key slots. */
  protectors: string[];
  escrow: "escrowed" | "not_escrowed" | "not_applicable";
  escrowReason?: string;
  lastRotation?: string;
  rotationDue: boolean;
  reportedAt: string;
}

export interface FleetReport {
  summary: {
    volumes: number;
    encrypted: number;
    suspended: number;
    notEscrowed: number;
    rotationDue: number;
    notEncrypted: number;
  };
  volumes: FleetVolume[];
  truncated?: boolean;
}

/** One line of an encryption history. */
export interface EncryptionEvent {
  id: string;
  deviceId: string;
  deviceName: string;
  volumeId: string;
  kind: "bitlocker" | "luks";
  mount: string;
  event: "appeared" | "changed" | "rotated" | "rotation_requested" | "removed";
  detail: string;
  occurredAt: string;
}

/** What the console shows of the keystore itself. */
export interface KeystoreSummary {
  state: "uninitialised" | "sealed" | "unsealed" | "unavailable";
  mode?: "tpm" | "passphrase" | "file";
  recoveryVerified: boolean;
  detail?: string;
  fileMode: boolean;
}

/** One of the keystore's open alerts (ADR-0081 section 7). `organizationId` is absent for a keystore-wide one. */
export interface KeystoreAlert {
  id: string;
  organizationId?: string;
  kind: string;
  subject?: string;
  severity: "warning" | "critical";
  detail: string;
  openedAt: string;
}

/** The notice of a read: who read which device's key, why. Never the key. */
export interface KeystoreNotice {
  id: string;
  device: string;
  deviceId: string;
  organizationId: string;
  by: string;
  approver?: string;
  reason: string;
  at: string;
}

/** An organization's keystore settings. The two-person switch is off until an organization turns it on. */
export interface KeystoreOrgSettings {
  twoPerson: boolean;
  /** The agent adds a key slot to each encrypted Linux volume it can unlock by itself; off until turned on. */
  luksEscrow: boolean;
  /** People holding the Recovery Key Approver add-on here. */
  approvers: number;
  /** Where the organization's escrow key rotation stands; absent until its first escrow makes the key. */
  key?: OrgKeyInfo;
}

/** The active escrow key's version, the KEK version wrapping it, how many retired keys are kept and how many records wait to move. */
export interface OrgKeyInfo {
  version: number;
  kekVersion: number;
  createdAt: string;
  retired: number;
  toMove: number;
  /** The retired keys, each with whether it may be destroyed yet. */
  retiredKeys?: RetiredEscrowKey[];
}

/** A retired escrow key: kept until its records have moved and 30 days have passed, then it can be destroyed. */
export interface RetiredEscrowKey {
  id: string;
  version: number;
  retiredAt?: string;
  drainedAt?: string;
  records: number;
  destroyableAfter?: string;
  destroyable: boolean;
}

/** One KEK version, metadata only. */
export interface KeystoreKekVersion {
  version: number;
  mode: string;
  state: string;
  open: boolean;
  createdAt: string;
  recoveryVerifiedAt?: string;
  /** How its recovery was proved: the code typed back, or the keystore's own check at setup with the bundle downloaded. */
  proof?: "code" | "self_check";
  /** It can be finished without the recovery code typed back, once its bundle was downloaded. */
  canConfirm?: boolean;
  /** When its recovery bundle was first downloaded from the console. */
  bundleTakenAt?: string;
}

/** The keystore's own status, for whoever manages platform settings. */
export interface KeystoreStatus {
  state: KeystoreSummary["state"];
  mode?: KeystoreSummary["mode"];
  primary: number;
  versions: KeystoreKekVersion[];
  recoveryVerified: boolean;
  detail?: string;
  /** When a sealed keystore started waiting to be opened. */
  sealedSince?: string;
  /** The keystore sees a TPM, so that protection can be chosen at setup. */
  tpmAvailable?: boolean;
  /** False where the server keeps setup at the host (EASYRMM_KEYSTORE_CONSOLE_SETUP=off). */
  consoleSetup?: boolean;
  /** How many organization keys each KEK version still wraps; a version with none is needed only by retained backups. */
  kekUsage?: { version: number; keys: number; missing?: boolean; orgs?: string[] }[];
  /** KEK versions a partial restore left out: what they wrapped cannot be read until a restore brings them. */
  lostVersions?: number[];
  /** For each version older than the one in use: whether it may be destroyed yet. */
  kekRetention?: KeystoreKekRetention[];
  /** Versions destroyed on purpose. */
  destroyed?: { version: number; destroyedAt: string }[];
}

/** One old KEK version's retention: kept while a key uses it and for 30 days after a newer one took over. */
export interface KeystoreKekRetention {
  version: number;
  keys: number;
  supersededAt?: string;
  destroyableAfter?: string;
  destroyable: boolean;
}

/**
 * GET /api/v1/keystore/recovery-file: everything a restore needs but the recovery code. The console adds the code in
 * the browser for the one file its administrator keeps; the server never has both.
 */
export interface KeystoreRecoveryFile {
  format: string;
  recoverySalt: string;
  bundles: unknown[];
}

/** Response from POST /api/v1/keystore/init: the recovery code, shown once and stored nowhere. */
export interface KeystoreInitResponse {
  recoveryCode: string;
  version: number;
}

/** How one escrowed protector stands after the keystore was restored (ADR-0081, amended 2026-12-03). */
export type EscrowCheckResult =
  /** The restored keystore opens it. */
  | "fine"
  /** Not settled yet. */
  | "checking"
  /** It does not open: the device must escrow it again. */
  | "again"
  /** The device was asked to escrow it again and has not yet. */
  | "waiting"
  /** The organization's key cannot be opened (a key version is missing): escrowing again cannot help. */
  | "lost"
  /** The computer reports this key and nothing is kept for it. */
  | "missing";

/** A protector of a device that is not fine. It holds no key, ciphertext or fingerprint. */
export interface EscrowCheckProtector {
  volume: string;
  protector: string;
  kind: "bitlocker" | "luks";
  result: Exclude<EscrowCheckResult, "fine">;
}

/** One device's escrow after a restore. */
export interface EscrowCheckDevice {
  deviceId: string;
  device: string;
  organizationId: string;
  organization: string;
  /** How many of its protectors are fine. */
  fine: number;
  protectors: EscrowCheckProtector[];
}

/** GET /api/v1/keystore/escrow-check. `run` is absent until escrow was first checked again. */
export interface EscrowCheckReport {
  run?: { startedAt: string; startedBy: string; reason: "restore" | "requested"; finishedAt?: string };
  fine: number;
  checking: number;
  again: number;
  waiting: number;
  lost: number;
  missing: number;
  devices: EscrowCheckDevice[];
  truncated: boolean;
}

/** A two-person request to read a key (ADR-0081, slice 2). It never holds a key. */
export interface RecoveryKeyRequest {
  id: string;
  deviceId: string;
  device: string;
  volume: string;
  protector: string;
  requester: string;
  reason: string;
  ticket?: string;
  state: "pending" | "approved" | "denied" | "used";
  approver?: string;
  createdAt: string;
  expiresAt: string;
  decidedAt?: string;
  mine: boolean;
  canDecide: boolean;
}

export interface DeviceEscrow {
  /** The caller holds the read permission here. */
  canRead: boolean;
  /** A read waits for a second person's approval. */
  twoPerson: boolean;
  /** The caller may turn BitLocker on here (device.bitlocker.manage). */
  canEnable?: boolean;
  /** The caller may suspend, resume, turn off, add or rotate a recovery key here (device.bitlocker.manage). */
  canManage?: boolean;
  /** False where the device cannot escrow here: neither a Windows nor a Linux device, or outside the dev scope. */
  applicable: boolean;
  keystore: KeystoreSummary;
  volumes: EscrowVolume[];
}

// ---- Compliance (ADR-0078, slices C1 and C2) ----

export interface ComplianceSettings {
  enabled: boolean;
  freshnessDays: number;
  scanSchedule: "weekly" | null;
  scanProfile: string | null;
  /** How long records are kept before an administrator may purge them (ADR-0078, section 11); 6 by default. */
  retentionYears: number;
}

/** The shared weighted score (ADR-0082): the weight of the controls in place over the weight of those that apply. */
export interface ComplianceScore {
  word: PostureWord;
  percent: number | null;
  passingWeight: number;
  applicableWeight: number;
  meeting: number;
  failing: number;
  cannotTell: number;
  notApplicable: number;
}

/** What the retention purge would remove (preview), or removed (done). */
export interface RetentionPreview {
  years: number;
  cutoff: string;
  results: number;
  evidence: number;
  done: boolean;
}

export interface ComplianceProfile {
  key: string;
  version: string;
  title: string;
  platform: unknown;
  frameworkKey: string | null;
  controls: number;
}

export interface CompliancePack {
  key: string;
  version: string;
  kind: string;
  title: string;
  reviewState: string;
  enabled: boolean;
  framework?: string;
  /** Packs of public documents that EasyRMM ships can be exported as an OSCAL catalog. */
  licenceClass?: string;
}

/** Counts of an organization's or a site's latest stored results, in the console's words (section 9). */
export interface ComplianceSummary {
  enabled: boolean;
  devices: number;
  meets: number;
  doesNotMeet: number;
  cannotTell: number;
  stale: number;
  failingDevices: number;
  lastScan: string | null;
  disclaimer: string;
  score: ComplianceScore;
}

export type RequirementStatus = "checked_meets" | "checked_not_meets" | "not_assessed" | "not_applicable";

export interface FrameworkOutcome {
  reqId: string;
  status: RequirementStatus;
  label: string;
  reason?: string;
  failing?: { deviceId: string; controlId: string }[];
  outOfScopeFailing?: { deviceId: string; controlId: string }[];
  controls?: string[];
  meeting: number;
  cannotTell: number;
}

/** A framework's roll-up for an organization, or for one computer. */
export interface FrameworkStatus {
  framework: string;
  version: string;
  title: string;
  scanId: string | null;
  coverage: { total: number; checked: number; partly: number; organisational: number; noCheckYet: number };
  counts: Partial<Record<RequirementStatus, number>>;
  requirements: FrameworkOutcome[];
  inScope: number;
  disclaimer: string;
  notes?: string[];
  titles: Record<string, string>;
  score: ComplianceScore;
}

export type FixTier = "T1" | "T2" | "T3";
export type FixState =
  | "open"
  | "awaiting_approval"
  | "applying"
  | "applied"
  | "verified"
  | "not_verified"
  | "failed"
  | "undoing"
  | "undone"
  | "declined"
  | "resolved";

export interface FixWarning {
  id: string;
  version: number;
  tier: FixTier;
  title: string;
  paragraphs: string[];
  undoNote: string;
  typedRequired: boolean;
  stepUpRequired: boolean;
  sha256: string;
}

/** A lock-out guard of the Windows hardening script that a typed agreement may lift, item by item (ADR-0078). */
export interface FixGuard {
  key: string;
  title: string;
  lifts: string;
}

export interface FixItem {
  id: string;
  organizationId: string;
  deviceId: string;
  siteId: string;
  deviceName: string;
  platform: string;
  controlId: string;
  controlVersion: number;
  title: string;
  severity: string;
  tier: FixTier;
  state: FixState;
  observed: unknown;
  expected: unknown;
  warning: FixWarning | null;
  preconditions: string[];
  /** The lock-out guards a typed agreement may lift for this item, and the ones its fix was agreed to without (ADR-0078). */
  guards: FixGuard[];
  liftedGuards: string[];
  /** The fix renames a built-in account: it needs a new name, and newName is the one agreed to. */
  needsName?: boolean;
  newName?: string;
  undoKind: "restore_backup" | "reverse_action" | "none";
  needsRestart: boolean;
  requirements: { framework: string; id: string }[];
  applyBlocked: string;
  requiresTyped: boolean;
  requiresStepUp: boolean;
  requiresApproval: boolean;
  canUndo: boolean;
  outcome: { act: string; result?: string; before?: string; after?: string; changedAt?: string; reason?: string } | null;
  failReason: string;
  decline: { kind: "accepted_risk" | "deferred"; reason: string; expiresAt: string | null } | null;
  applyJobId: string | null;
  undoJobId: string | null;
  requestedBy: string | null;
  createdAt: string;
  updatedAt: string;
}

export interface FixAgreementRecord {
  id: string;
  act: "apply" | "undo" | "approve";
  userId: string | null;
  at: string;
  warningId: string;
  warningSha256: string;
  controlVersion: number;
  typedText: string | null;
  stepUp: boolean;
  preconditions: string[];
}

export interface FixItemDetail extends FixItem {
  agreements: FixAgreementRecord[];
}

export interface FixSettings {
  requireApproval: FixTier[];
}

export interface DeviceComplianceResult {
  controlId: string;
  controlVersion: number;
  title: string;
  state: string;
  word: "meets" | "does not meet" | "cannot tell";
  checkedAt: string;
  scanId: string;
}

// The CMMC assessment workspace (ADR-0078, slice C5).
export type AssessmentState = "draft" | "in_review" | "approved" | "archived";
export type Determination = "met" | "not_met" | "not_applicable" | "not_assessed";

export interface Assessment {
  id: string;
  organizationId: string;
  framework: string;
  frameworkVersion: string;
  title: string;
  assessor: string;
  state: AssessmentState;
  approvedAt: string | null;
  supersedes: string | null;
  scanId: string | null;
  createdAt: string;
  updatedAt: string;
  frozen: boolean;
}

export interface ScoreRange {
  low: number;
  high: number;
  number: number | null;
  notMet: number;
  unassessed: number;
  met: number;
  sspMissing: boolean;
  l1Met: number;
  l1Of: number;
}

export interface GateSide {
  score: number;
  scoreOk: boolean;
  blockers: { reqId: string; reason: string }[];
  within: boolean;
}

export interface Gate {
  minScore: number;
  low: GateSide;
  high: GateSide;
  overdue: string[];
  outcome: "within" | "possible" | "outside";
}

export interface AssessmentDetail extends Assessment {
  score: ScoreRange;
  gate: Gate;
  counts: Record<string, number>;
  disclaimer: string;
  note: string;
}

export interface ScopeItem {
  id: string;
  deviceId: string | null;
  groupId: string | null;
  name: string;
  kind: "computer" | "group";
  category: string;
  reason: string;
}

export interface ScopeState {
  items: ScopeItem[];
  unlisted: number;
}

export interface RequirementRow {
  reqId: string;
  nistId: string;
  title: string;
  family: string;
  class: string;
  weight: number;
  status: Determination;
  origin: string;
  partial: boolean;
  hasPartial: boolean;
  responsibility: "customer" | "msp" | "inherited" | "shared";
  ownerUser: string | null;
  nextReview: string | null;
  statement: string;
  objectives: number;
  objectivesMet: number;
  evidence: number;
  /** A determination was recorded for the whole requirement before it had objectives; some objective still has none of its own. */
  needsObjectives: boolean;
  /** That older whole-requirement determination (set only when needsObjectives is). */
  wholeDetermination?: Determination;
}

export interface ObjectiveView {
  id: string;
  text: string;
  methods: string[];
  controls: string[];
  whole: boolean;
  determination: Determination;
  source: string;
  method: string;
  note: string;
  decidedAt: string | null;
  expired: boolean;
}

export interface AttestationView {
  id: string;
  objectives: string[];
  statement: string;
  signer: string;
  signedAt: string;
  expiresAt: string;
  expired: boolean;
}

export interface EvidenceView {
  id: string;
  kind: string;
  title: string;
  mediaType: string;
  fileName: string;
  size: number | null;
  url: string;
  sha256: string;
  collectedAt: string;
  collector: string | null;
  expiresAt: string | null;
  supersededBy: string | null;
  expired: boolean;
}

export interface RequirementDetail extends RequirementRow {
  text: string;
  objectiveList: ObjectiveView[];
  attestations: AttestationView[];
  evidenceList: EvidenceView[];
}

export interface PoamMilestone {
  id: string;
  title: string;
  due: string | null;
  status: "open" | "done";
  done: boolean;
}

export interface PoamItem {
  id: string;
  reqId: string;
  nistId: string;
  title: string;
  weakness: string;
  points: number;
  eligible: boolean;
  eligibilityReason: string;
  status: "draft" | "open" | "in_progress" | "closed" | "accepted";
  openedOn: string;
  closesBy: string;
  overdue: boolean;
  resources: string;
  scheduledCompletion: string | null;
  milestones: PoamMilestone[];
  requirementStatus: Determination;
}

export interface PoamBoard {
  items: PoamItem[];
  note: string;
}

export interface SspSection {
  position: number;
  sectionId: string;
  heading: string;
  body: string;
  generated: boolean;
  hint: string;
}

export interface SspDocument {
  id: string | null;
  kind: string;
  templateId: string;
  title: string;
  version: number;
  sections: SspSection[];
  exists: boolean;
}

export interface RefreshResult {
  scanId: string | null;
  updated: number;
  keptStated: number;
  inScope: number;
  notes: string[];
}

// Notification channels, notices and the delivery log (ADR-0053, slice 3).
export type NotificationKind = "email" | "webhook" | "slack" | "teams";
export type NotificationState = "sending" | "failing" | "waiting_for_approval" | "off";

export interface NotificationApproval {
  state: "requested" | "approved";
  host: string;
  port: number;
  proposed: string[];
  prefixes: string[];
  requestedAt: string;
  approvedAt?: string;
}

export interface NotificationChannel {
  id: string;
  organizationId: string | null;
  platform: boolean;
  /** A platform channel seen by an organization it is shared with: its name and kind only. */
  shared: boolean;
  kind: NotificationKind;
  name: string;
  enabled: boolean;
  state?: NotificationState;
  recipients?: string[];
  host?: string;
  port?: number;
  hasAuthority?: boolean;
  legacyHeaders?: boolean;
  lastError?: string;
  failingSince?: string;
  lastSuccessAt?: string;
  lastAttemptAt?: string;
  pending: number;
  approval?: NotificationApproval;
  sharedWith?: { organizationId: string; sharedAt: string }[];
}

export interface NotificationChannelInput {
  organizationId?: string | null;
  kind?: NotificationKind;
  name?: string;
  enabled?: boolean;
  recipients?: string[];
  url?: string;
  trustedAuthority?: string;
}

export interface NotificationTestResult {
  deliveryId: string;
  status: "pending" | "sent" | "failed" | "dropped";
  message: string;
}

export interface ChannelSecrets {
  url: string;
  secret: string;
}

export interface NotificationQuota {
  channels: number;
  rules: number;
  testsPerHour: number;
  messagesPerHour: number;
}

export interface PlatformNotice {
  id: string;
  organizationId: string | null;
  kind: string;
  subject: string;
  title: string;
  detail: string;
  openedAt: string;
  acknowledgedAt?: string;
  resolvedAt?: string;
}

export interface DeliveryLogRow {
  id: string;
  channelId: string | null;
  kind: string;
  event: string;
  status: "pending" | "sent" | "failed" | "dropped";
  attempts: number;
  queuedAt: string;
  endedAt?: string;
  nextAttemptAt?: string;
  lastError?: string;
  mailReply?: string;
  recipients: { recipient: string; status: string; error?: string; sentAt?: string }[];
}

/** One name's certificate, as the Certificates page shows it (ADR-0055). It carries no key. */
export interface TlsNameStatus {
  name: string;
  role?: string;
  state: "valid" | "renewing" | "waiting_dns" | "failing" | "expired" | "pending";
  imported: boolean;
  serial?: string;
  issuer?: string;
  notBefore?: string;
  notAfter?: string;
  renewalDue?: string;
  ariStart?: string;
  ariEnd?: string;
  ariExplanation?: string;
  nextAttemptAt?: string;
  failingSince?: string;
  waitingDnsSince?: string;
  lastError?: string;
  failures: number;
  alert: "none" | "warning" | "critical";
  alertReason?: string;
  retryRefusedUntil?: string;
  servedSerial?: string;
  pendingSerial?: string;
  pendingReadyAt?: string;
}

export interface TlsStatus {
  directory: string;
  email: string;
  account: boolean;
  held: boolean;
  names: TlsNameStatus[];
  warnings: string[];
  now: string;
}

export interface TlsOverview {
  mode: string;
  managed: boolean;
  status?: TlsStatus;
  /** DNS names whose certificate source can be moved (5b2). */
  names?: string[];
  canAcme?: boolean;
}

/** ADR-0055, slice 5b2: where a DNS name's certificate comes from, and a move between sources. */
export type TlsSource = "env" | "acme" | "authority";

export type TlsAddedNameState = "pending" | "trusted" | "untrusted";

/** One name checked before it is added (ADR-0055, 5b3). */
export interface TlsNameCheck {
  name: string;
  addresses: string[];
  points: boolean;
  error?: string;
}

/** The name pair added to an IP install (ADR-0055, 5b3). */
export interface TlsAddedName {
  console: string;
  mesh: string;
  state: TlsAddedNameState;
  addedAt: string;
  trustedAt?: string;
  held: Record<string, boolean>;
  reachable: boolean;
  lastFetchAt?: string;
  lastFetchOkAt?: string;
  lastFetchError?: string;
  lastBrowserOkAt?: string;
  agentsAsked: number;
  agentsPassed: number;
}

export interface TlsSourceName {
  name: string;
  source: TlsSource;
  moveTarget?: TlsSource;
  moveStartedAt?: string;
  moveNotes: string[];
}

export interface TlsMoveDevice {
  deviceId: string;
  hostname: string;
  lastSeen?: string;
  /** "stale" does not block; "outside_scope" blocks. */
  state: "passed" | "failed" | "pending" | "stale" | "outside_scope";
  error?: string;
  scopes: string[];
}

export interface TlsMoveProgress {
  name: string;
  source: TlsSource;
  target: TlsSource;
  startedAt: string;
  notes: string[];
  devices: TlsMoveDevice[];
  waiting: number;
  swapDelaySeconds: number;
}

export interface TlsCheck {
  id: string;
  title: string;
  status: "ok" | "warn" | "fail";
  detail: string;
  fix?: string;
}

/** A dimension of a notification rule whose values are rows: organizations, sites or device groups (ADR-0053). */
export interface RuleListFilter {
  mode: "any" | "list";
  ids: string[];
}

/** A dimension whose values are words: kinds of device, severities, conditions, disk-health checks. */
export interface RuleValueFilter {
  mode: "any" | "list";
  values: string[];
}

export interface NotificationRule {
  id: string;
  organizationId: string | null;
  platform: boolean;
  source: "alerts" | "notices";
  name: string;
  enabled: boolean;
  organizations: RuleListFilter;
  sites: RuleListFilter;
  groups: RuleListFilter;
  deviceKinds: RuleValueFilter;
  severities: RuleValueFilter;
  conditions: RuleValueFilter;
  checks: RuleValueFilter;
  waitMinutes: number;
  onResolve: boolean;
  onAcknowledge: boolean;
  reminderHours: number;
  ignoreWindows: boolean;
  groupOutages: boolean;
  singleAlerts: boolean;
  channelIds: string[];
  /** A list emptied by deletions: the rule stays in list mode and matches nothing. */
  matchesNothing: boolean;
  createdAt: string;
  updatedAt: string;
}

export type NotificationRuleInput = Omit<NotificationRule, "id" | "platform" | "matchesNothing" | "createdAt" | "updatedAt">;

export interface MaintenanceWindow {
  id: string;
  organizationId: string;
  siteId: string;
  siteName?: string;
  name: string;
  kind: "weekly" | "once";
  /** 0 Sunday to 6 Saturday; a window across midnight belongs to the day it starts. */
  days: number[];
  /** A weekly window's start, "15:04", in the site's time zone. */
  start?: string;
  /** A one-off window's start, "2006-01-02T15:04", as the site's clock reads it. */
  startsAt?: string;
  lengthMinutes: number;
  enabled: boolean;
  /** What the window is for: it holds notifications, allows scheduled tasks, or both. */
  purpose: WindowPurpose;
  active: boolean;
  createdAt: string;
  canEdit: boolean;
}

export type WindowPurpose = "notifications" | "tasks" | "both";

export type MaintenanceWindowInput = Pick<MaintenanceWindow, "name" | "kind" | "days" | "lengthMinutes" | "enabled" | "purpose"> & { start?: string; startsAt?: string };

export interface FleetSilence {
  id: string;
  startedAt: string;
  counted: number;
}

export interface QuarantinedRow {
  id: number;
  subjectType: string;
  subjectId: string;
  event: string;
  error: string;
  failedRuns: number;
  createdAt: string;
  held: number;
}

// The registry editor (ADR-0067, slice 1).

/** A read the server accepted: the run to follow, and the key as the server read it. */
export interface RegistryRun {
  jobId: string;
  runId: string;
  op: RegistryOp;
  hive: RegistryHive;
  view: RegistryView;
  path: string[];
  expiresAt: string;
}

export type RegistryOp = "list" | "value" | "search" | "export" | "prepare" | "change" | "reveal" | "preview";
export type RegistryHive = "HKLM" | "HKU" | "HKCR" | "HKCC";
export type RegistryView = "64" | "32";

/** What a read asks for. Either `text` (the address bar) or `hive` and `path`. */
export interface RegistryQuery {
  op: RegistryOp;
  view: RegistryView;
  hive?: RegistryHive;
  path?: string[];
  text?: string;
  valueName?: string;
  cursor?: { subkey?: string; value?: string };
  term?: string;
  depth?: number;
  /** A prepare without the owner and hardening warnings, which take seconds: ask again for them. */
  skipWarnings?: boolean;
}

/** reported: read; unavailable: Windows denied access; refused: EasyRMM's rule; not_found; unknown: no answer, with why. */
export type RegistryState = "reported" | "unavailable" | "not_found" | "refused" | "unknown";

export interface RegistryKeyInfo {
  kernel: string;
  subkeys: number;
  values: number;
  lastWrite?: string;
  readAt: string;
  link?: string;
}

export interface RegistrySubkey {
  name: string;
  rawName?: string;
  /** -1 when the agent ran out of time before it opened the key. */
  subkeys: number;
  values: number;
  lastWrite?: string;
  state?: "" | "link" | "denied" | "refused";
  target?: string;
  rule?: string;
  label?: string;
}

export interface RegistryValue {
  name: string;
  rawName?: string;
  /** The registry's type number. */
  type: number;
  size: number;
  masked?: boolean;
  noData?: boolean;
  denied?: boolean;
  text?: string;
  items?: string[];
  number?: number;
  decimal?: string;
  base64?: string;
  raw?: string;
  display?: string;
  odd?: boolean;
  cut?: boolean;
  /** A revealed masked value's data is kept apart; this names it for the reveal call. */
  ref?: string;
}

export interface RegistryMatch {
  kind: "key" | "valueName" | "data" | "link";
  path: string[];
  name?: string;
  type?: number;
}

export interface RegistryEnd {
  complete: boolean;
  stoppedBy?: "depth" | "matches" | "keys" | "time" | "size" | "exportKeys";
  firstUnvisited?: string[];
  visited?: number;
  matches?: number;
  moreSubkeys?: boolean;
  moreValues?: boolean;
  nextSubkey?: string;
  nextValue?: string;
  elapsedMs: number;
}

export interface RegistryResult {
  state: RegistryState;
  reason?: string;
  complete: boolean;
  kind: string;
  runStatus: string;
  op?: RegistryOp;
  hive?: RegistryHive;
  view?: RegistryView;
  path?: string[];
  readAt?: string;
  agentVersion?: string;
  rules?: number;
  key?: RegistryKeyInfo;
  subkeys?: RegistrySubkey[];
  values?: RegistryValue[];
  matches?: RegistryMatch[];
  end?: RegistryEnd;
  refused?: { path: string[]; rule: string; kernel?: string }[];
  exportKeys?: number;
  exportValues?: number;
  /** A prepare's answer: what a change would touch. */
  prep?: RegistryPrep;
  /** A change's backups and outcomes, by item. */
  backups?: RegistryBackup[];
  outcomes?: RegistryOutcome[];
  /** The items of an import that were made and then put back by the agent, after a later one was not made. */
  rollbacks?: { i: number; ok: boolean; message?: string }[];
  /** A preview's items: what an import would do to each. */
  diffs?: RegistryDiff[];
}

// The registry editor's writes (ADR-0067, slice 2).

export type RegistryDiffState = "added" | "changed" | "deleted" | "unchanged" | "unknown" | "refused";

/** One operation of an import compared with the computer. */
export interface RegistryDiff {
  i: number;
  state: RegistryDiffState;
  message?: string;
  /** What a value holds now. */
  type?: number;
  size?: number;
  protected?: boolean;
  why?: string;
  /** owner or cannot_tell, from the one ownership reader; policy names the owner's policy. */
  owner?: "owner" | "cannot_tell";
  policy?: string;
  hardening?: string;
}

/** Who else sets a value (or the values under a key), from ADR-0054's reader. */
export interface RegistryOwner {
  result: "owner" | "none" | "cannot_tell";
  owner?: string;
  policy?: string;
  reasons?: string[];
  note?: string;
  asked?: number;
  owned?: number;
}

/** A masked value shown once, after step-up. */
export interface RegistryRevealed {
  path: string[];
  value: RegistryValue;
}

export interface RegistryDataRemoved {
  results: number;
  resultBytes: number;
  inputBytes: number;
  maskedValues: number;
}

export interface RegistryPrep {
  exists: boolean;
  /** Writing here needs step-up and the device's name typed. */
  protected?: boolean;
  why?: string;
  type?: number;
  size?: number;
  masked?: boolean;
  sha256?: string;
  lastWrite?: string;
  keys?: number;
  values?: number;
  bytes?: number;
  /** Why the key cannot be deleted and backed up. */
  undeletable?: string;
  /** Who else sets the value, or the values under the key; absent outside HKEY_LOCAL_MACHINE. */
  owner?: RegistryOwner;
  /** The Windows hardening module whose record lists the value (or one under the key). */
  hardening?: string;
}

export type RegistryAction = "create_key" | "set_value" | "delete_value" | "delete_key";

export interface RegistryExpect {
  absent?: boolean;
  type?: number;
  sha256?: string;
  lastWrite?: string;
}

/** A value as the console types it: the one field of its type. */
export interface RegistryValueIn {
  text?: string;
  items?: string[];
  number?: number;
  decimal?: string;
  base64?: string;
}

export interface RegistryChangeItem {
  action: RegistryAction;
  path: string[];
  name?: string;
  type?: number;
  value?: RegistryValueIn;
  expect?: RegistryExpect;
}

export interface RegistryChangeRequest {
  hive: RegistryHive;
  view: RegistryView;
  items: RegistryChangeItem[];
  confirmName?: string;
}

export interface RegistryImportRow {
  line: number;
  action: RegistryAction;
  path: string[];
  name?: string;
  type?: number;
  size?: number;
  ensure?: boolean;
}

/** What a .reg file would do, read by the server without touching the device. */
export interface RegistryImportPreview {
  hive: RegistryHive;
  view: RegistryView;
  bytes: number;
  operations: number;
  keysEnsured: number;
  keysDeleted: number;
  valuesSet: number;
  valuesDeleted: number;
  rows: RegistryImportRow[];
  more: number;
  protected: string[];
  /** The read that compares every operation with the computer; absent when it cannot be made (diffNote says why). */
  diffRunId?: string;
  diffNote?: string;
}

export interface RegistryChangeRun {
  jobId: string;
  runId: string;
  items: number;
  protected: boolean;
  expiresAt: string;
}

/** What an organization, site or device group resolves to for a job, shown before it runs (ADR-0064, Targets). */
export interface TargetLeftOut {
  reason: string;
  count: number;
  site?: string;
  text: string;
}

export interface TargetCounts {
  kind: "organization" | "site" | "group" | "tag";
  id: string;
  /** The tag of a tag selection; its id is the organization. */
  tag?: string;
  label: string;
  selected: number;
  willRun: number;
  leftOut: TargetLeftOut[];
  /** The counts in a sentence: "312 devices: 290 will run it; 8 are …". */
  summary: string;
}

/** What a .reg file does, read by the server for a bulk import. */
export interface RegistryImportSummary {
  hive: RegistryHive;
  bytes: number;
  operations: number;
  keysEnsured: number;
  keysDeleted: number;
  valuesSet: number;
  valuesDeleted: number;
  /** Why the keys the file touches are protected, once each. */
  protected: string[];
}

/** A selection's counts (none for devices chosen one by one) and, with a .reg file, what the file does. */
export type TargetPreview = Partial<TargetCounts> & { import?: RegistryImportSummary; devices?: TargetDevice[] };

/** One device of a selection and what the job does with it. */
export interface TargetDevice {
  id: string;
  name: string;
  site: string;
  willRun: boolean;
  reason?: string;
  /** Why it is left out, in words that follow its name ("has no agent"). */
  why?: string;
}

/** The selection a job was made from, kept with it. */
export interface JobSelection {
  kind: TargetCounts["kind"];
  id: string;
  tag?: string;
  label: string;
  counts: TargetCounts;
}

export interface RegistryBulkRun {
  jobId: string;
  runs: { runId: string; deviceId: string }[];
  devices: number;
  items: number;
  protected: boolean;
  expiresAt: string;
}

export interface RegistryUndoAllResult {
  undone: { runId: string; deviceId: string }[];
  skipped: { runId: string; deviceId: string; reason: string }[];
}

export interface RegistryBackup {
  i: number;
  action: string;
  path: string[];
  name?: string;
  existed: boolean;
  type?: number;
  size?: number;
  masked?: boolean;
  data?: string;
  /** A masked value's data is kept apart; this names it. */
  ref?: string;
  /** A deleted key's subtree, kept for undo. */
  tree?: unknown[];
}

export interface RegistryOutcome {
  i: number;
  ok: boolean;
  code: string;
  message?: string;
  after?: { existed: boolean; type?: number; size?: number; masked?: boolean; data?: string };
}

export interface RegistryChangeRow {
  id: string;
  runId: string;
  jobId: string;
  item: number;
  hive: RegistryHive;
  view: RegistryView;
  path: string[];
  valueName?: string;
  action: string;
  ok: boolean;
  code: string;
  message?: string;
  beforeType?: number;
  beforeSize?: number;
  afterType?: number;
  afterSize?: number;
  protected: boolean;
  undoesRunId?: string;
  by: string;
  at: string;
  canUndo: boolean;
  undone: boolean;
  /** The change's data (its result and backups) is still kept. */
  dataKept: boolean;
}

// The event viewer (ADR-0068, slice 1).

export type EventlogOp = "channels" | "query" | "event" | "provider" | "configure" | "undo" | "clear" | "summary" | "archives" | "export" | "file";

export interface EventlogIdRange {
  from: number;
  /** 0 or absent for a single ID. */
  to?: number;
}

/** What the console asks for; the server builds the query from these typed filters. */
export interface EventlogRequest {
  op: EventlogOp;
  channels?: string[];
  levels?: number[];
  ids?: EventlogIdRange[];
  excludeIds?: EventlogIdRange[];
  providers?: string[];
  tasks?: number[];
  /** A keyword mask, decimal. */
  keywords?: string;
  time?: { last?: "1h" | "12h" | "24h" | "7d" | "30d"; from?: string; to?: string };
  text?: string;
  record?: number;
  provider?: string;
  /** The person's choice to see the Security log or command lines and scripts. */
  sensitive?: boolean;
  /** The next page of that run's query: the server holds the filters and the cursor. */
  previousRunId?: string;
  /** What a file operation writes (slice 5): an .evtx of the filter, or JSON lines of up to 100,000 events. */
  format?: "evtx" | "jsonl";
}

export interface EventlogRun {
  jobId: string;
  runId: string;
  op: EventlogOp;
  sensitive: boolean;
  expiresAt: string;
}

export type EventlogState = "reported" | "unavailable" | "not_found" | "refused" | "unknown";

export interface EventlogChannel {
  name: string;
  type: "admin" | "operational" | "analytic" | "debug";
  enabled: boolean;
  classic?: boolean;
  maxSize?: number;
  retention?: boolean;
  autoBackup?: boolean;
  count?: number;
  size?: number;
  oldest?: string;
  full?: boolean;
  state?: "denied";
  /** Settings of this log that Group Policy sets: a change here is put back at the next refresh. */
  policy?: ("maxSize" | "retention" | "autoBackup")[];
}

export interface EventlogDatum {
  name?: string;
  path?: string;
  value: string;
  hidden?: boolean;
  cut?: boolean;
}

export interface EventlogEvent {
  log: string;
  channel: string;
  record: number;
  provider: string;
  providerGuid?: string;
  id: number;
  qualifiers?: number;
  version: number;
  level: number;
  levelName?: string;
  task: number;
  taskName?: string;
  opcode: number;
  opcodeName?: string;
  keywords: string;
  keywordNames?: string[];
  /** Exactly as recorded, UTC. */
  time: string;
  /** The computer's offset from UTC at that instant, in seconds. */
  offset?: number;
  computer: string;
  userSid?: string;
  user?: string;
  pid?: number;
  tid?: number;
  data?: EventlogDatum[];
  dataDropped?: number;
  message?: string;
  messageNote?: string;
  messageHidden?: boolean;
  messageCut?: boolean;
  hidden?: string[];
  xml: string;
  tooLarge?: boolean;
}

export interface EventlogChannelCursor {
  channel: string;
  record: number;
  created?: string;
  oldest?: number;
  done?: boolean;
}

export interface EventlogPos {
  channel: string;
  state: "ok" | "not_found" | "denied" | "unavailable";
  reason?: string;
  created?: string;
  oldest?: number;
  oldestAt?: string;
  ascending?: boolean;
  cleared?: boolean;
  overwritten?: boolean;
}

export interface EventlogEnd {
  complete: boolean;
  returned: number;
  read: number;
  stoppedBy: "end" | "page" | "bytes" | "read" | "time" | "cancel";
  searchedBack?: string;
  hiddenEvents?: number;
  unreadable?: number;
  redacted?: number;
  dropped?: number;
  cursor?: { channels: EventlogChannelCursor[] };
  clock?: string;
}

export interface EventlogResult {
  state: EventlogState;
  reason?: string;
  complete: boolean;
  kind: string;
  runStatus: string;
  op?: EventlogOp;
  sensitive: boolean;
  readAt?: string;
  agentVersion?: string;
  rules?: number;
  /** The computer's clock when it ran. */
  clock?: string;
  arch?: string;
  crash?: { value: number; set: boolean; /** Free bytes on the volume that holds the logs. */ free?: number };
  channels?: EventlogChannel[];
  pos?: EventlogPos[];
  provider?: { name: string; guid?: string };
  events?: EventlogEvent[];
  end?: EventlogEnd;
  errors?: { code: string; channel?: string; message: string }[];
  /** What a configure or undo reported, and what a clear reported (ADR-0068, slices 4 and 6). */
  change?: EventlogChange;
  cleared?: EventlogCleared;
  /** A count's result, the archived logs on the computer, and the files a run handed back (slices 2 and 5). */
  summary?: EventlogSummary;
  archives?: EventlogArchive[];
  files?: EventlogFile[];
}

/** Counts of the events a filter selects, per provider, ID and level and per hour or day. */
export interface EventlogSummary {
  bucket: "hour" | "day";
  total: number;
  groups: { provider: string; id: number; level: number; count: number }[];
  omitted?: number;
  buckets: { start: string; count: number }[];
}

/** An archived log in the computer's log folder: `name` is what a search names as its log. */
export interface EventlogArchive {
  name: string;
  channel: string;
  size: number;
  modified: string;
}

/** A file a run handed back, kept 24 hours: an .evtx (zip), JSON lines (gzip) or a clear's backup (zip). */
export interface EventlogFile {
  id: string;
  kind: "evtx" | "jsonl" | "backup";
  name: string;
  status: "uploading" | "staged" | "checking" | "ready" | "refused";
  reason?: string;
  size: number;
  events?: number;
  expiresAt: string;
}

/** A diagnostic the console offers as a saved filter, the same for everyone. */
export interface EventlogPreset {
  key: string;
  name: string;
  description: string;
  channels: string[];
  providers?: string[];
  ids?: EventlogIdRange[];
  levels?: number[];
  time?: { last?: "1h" | "12h" | "24h" | "7d" | "30d" };
  sensitive?: boolean;
}

/** A person's own saved search: every filter but the text, which is typed again (`hasText` says there was some). */
export interface EventlogSavedSearch {
  id: string;
  name: string;
  filter: {
    channels: string[];
    levels?: number[];
    ids?: EventlogIdRange[];
    excludeIds?: EventlogIdRange[];
    providers?: string[];
    tasks?: number[];
    keywords?: string;
    time?: { last?: "1h" | "12h" | "24h" | "7d" | "30d"; from?: string; to?: string };
  };
  hasText: boolean;
  createdAt: string;
}

/** What the exported files take of the space kept for them, in bytes (Super Administrators set the limit). */
export interface EventlogFilesLimit {
  used: number;
  limit: number;
}

export type EventlogMode = "overwrite" | "archive" | "keep";

/** A channel's setting as a change read it. */
export interface EventlogChannelState {
  enabled: boolean;
  /** Bytes. */
  maxSize: number;
  mode: EventlogMode | "";
  type?: string;
}

export interface EventlogChange {
  channel: string;
  before: EventlogChannelState;
  after: EventlogChannelState;
  /** False when nothing was changed; `note` says why. */
  applied: boolean;
  crash?: { value: number; set: boolean };
  note?: string;
}

export interface EventlogCleared {
  channel: string;
  countBefore: number;
  sizeBefore: number;
  backup?: string;
  backupSize?: number;
  backupSha256?: string;
  cleared: boolean;
  countAfter: number;
  note?: string;
}

/** What the console asks for to change a log: its size, retention or on/off setting, an undo, or a clear. */
export interface EventlogManageRequest {
  op: "configure" | "undo" | "clear";
  channel: string;
  setting?: { maxSize?: number; mode?: EventlogMode; enabled?: boolean };
  /** The configure an undo puts back. */
  previousRunId?: string;
  /** The person read the warnings. */
  agreed: boolean;
  /** Typed to confirm a clear, or a change of the Security log's size. */
  typedDevice?: string;
  typedChannel?: string;
}

/** One chain's verification on a device (ADR-0055, slice 5b1). */
export interface TlsTrustCheck {
  /** Whose trust was checked: the EasyRMM agent's own, or the EasyPatch agent's (checked by the EasyRMM agent). */
  scope: "agent" | "easypatch";
  host: string;
  purpose: "served" | "fallback" | "target";
  state: "pending" | "passed" | "failed";
  error?: string;
  /** A Linux device's EasyPatch result: the EasyRMM agent checked it against the system's bundle, which the EasyPatch agent may read differently. */
  standIn?: boolean;
  requestedAt: string;
  checkedAt?: string;
}

/** What a device's agent trusts, as the server learned it by asking the agent to verify chains. */
export interface TlsTrust {
  capable: boolean;
  origin?: string;
  trusts?: "system" | "ca-file" | "system+ca-file";
  widened: boolean;
  reportedAt?: string;
  refused?: string;
  checks: TlsTrustCheck[];
  unprotected: boolean;
  reinstall?: { reason: string; fix: string };
  canTerminal: boolean;
  platform: string;
  siteId: string;
}

// ---------------------------------------------------------------------------------------------
// Scheduled tasks (feature 11)
// ---------------------------------------------------------------------------------------------

export type ScheduleKind = "once" | "daily" | "weekly" | "monthly" | "interval";
export type ScheduledTaskState = "active" | "paused" | "canceled" | "completed";
export type MissedRunRule = "skip" | "run_asap";
export type ScheduledRunState = "pending" | "running" | "succeeded" | "failed" | "skipped";

export interface TaskSchedule {
  kind: ScheduleKind;
  /** A one-time schedule's day, year-month-day. */
  date?: string;
  /** Hours and minutes, 15:04, in the zone of the site or organization. */
  at?: string;
  /** Weekly: 0 (Sunday) to 6. */
  days?: number[];
  dayOfMonth?: number;
  everyMinutes?: number;
}

/** What a scheduled task does: run a library script, or one of EasyRMM's own actions. */
export type TaskStepKind = "script" | "software" | "restart" | "shutdown" | "service" | "selftest";

export interface TaskStep {
  /** A software step's action. */
  software?: {
    action: "install" | "upgrade" | "uninstall";
    manager: "winget" | "chocolatey" | "system" | "private";
    package: string;
    version?: string;
    /** An uploaded package's file, for manager "private". */
    packageId?: string;
    sha256?: string;
    installerType?: InstallerType;
    size?: number;
  };
  /** A service step's action: service_start, service_stop or service_restart. */
  action?: "service_start" | "service_stop" | "service_restart" | "short" | "extended";
  service?: string;
  /** Restart and shutdown: limit to one platform (empty is both). A service step needs one. */
  platform?: "windows" | "linux" | "";
}

export interface ScheduledTask {
  id: string;
  organizationId: string;
  organizationName: string;
  siteId: string | null;
  siteName: string;
  name: string;
  schedule: TaskSchedule;
  stepKind: TaskStepKind;
  step: TaskStep;
  /** Null unless the step is a script. */
  scriptId: string | null;
  scriptName: string;
  scriptSha256: string;
  /** The library's script is no longer the pinned one; runs fail until the task is saved with the new one. */
  scriptChanged: boolean;
  /** The hash of the library's script now; a retry names it to run that version and pin the task to it. */
  scriptCurrentSha256: string;
  /**
   * The script is gone from the library: it was deleted, or it was a built-in script this version of EasyRMM no longer
   * has. Runs fail until the task is given another script.
   */
  scriptMissing: boolean;
  scriptArgs: string[];
  /** The devices named, or the selection resolved again at each run with the number of devices confirmed for it. */
  targets: { deviceIds: string[]; selection?: { kind: "organization" | "site" | "group" | "tag"; id: string; tag?: string }; confirmed?: number };
  timezone: string;
  missedRunRule: MissedRunRule;
  waitHours: number;
  /** The maintenance window the task is held to: it fires only while that window is open. */
  windowId: string | null;
  windowName: string;
  /** A site's devices start spread over this many minutes; 0 starts them together. */
  staggerMinutes: number;
  /** Offline devices get no job. */
  onlyIfOnline: boolean;
  ownerId: string;
  ownerEmail: string;
  /** A restart, shutdown, service stop or restart, or uninstall waits for a second person's approval. */
  needsApproval: boolean;
  approved: boolean;
  approvedAt: string | null;
  approvedByEmail: string;
  state: ScheduledTaskState;
  nextRunAt: string | null;
  lastRunAt: string | null;
  createdAt: string;
  updatedAt: string;
  canEdit: boolean;
}

export interface ScheduledTaskInput {
  name: string;
  organizationId: string;
  siteId: string | null;
  stepKind?: TaskStepKind;
  step?: TaskStep;
  scriptId?: string;
  scriptArgs: string[];
  deviceIds: string[];
  /** A group or a tag instead of every device here (script tasks); confirmCount is the number it resolves to now. */
  selection?: { kind: "group" | "tag"; id: string; tag?: string };
  confirmCount?: number;
  schedule: TaskSchedule;
  missedRunRule: MissedRunRule;
  waitHours: number;
  windowId?: string | null;
  staggerMinutes?: number;
  onlyIfOnline?: boolean;
}

export interface ScheduledTaskRun {
  id: string;
  taskId: string;
  occurrenceKey: string;
  scheduledFor: string;
  state: ScheduledRunState;
  detail: string;
  startedAt: string | null;
  completedAt: string | null;
  jobIds: string[];
  /** What the run's jobs came to once all had ended; empty until then. */
  outcome: "" | "succeeded" | "partial" | "failed";
  assessedAt: string | null;
  retryOf: string | null;
  /** The computers whose job failed, timed out, was lost or expired: what a retry reaches. */
  failed: number;
  /** The failed computers were already retried. */
  retried: boolean;
  /** The execution report; only on a single run. */
  report?: ScheduledRunReport;
}

export interface ScheduledRunReport {
  total: number;
  succeeded: number;
  failed: number;
  canceled: number;
  statuses: Record<string, number>;
  devices: { deviceId: string; name: string; status: string; exitCode?: number; error?: string; jobId: string }[];
  truncated: boolean;
}

/** What a task would do if it fired now. */
export interface ScheduledTaskPreview {
  devices: { id: string; name: string; platform: string; online: boolean }[];
  count: number;
  offline: number;
  /** Why it would not start now; empty when it would. */
  held: string;
}

export interface ScheduleCalendarEntry {
  kind: "run" | "upcoming";
  taskId: string;
  taskName: string;
  stepKind: TaskStepKind;
  organizationId: string;
  organizationName: string;
  siteId: string | null;
  siteName: string;
  at: string;
  state: string;
  outcome: string;
  runId: string | null;
  windowName: string;
  /** This coming run falls outside the maintenance window its task is held to, so it would be skipped. */
  outsideWindow: boolean;
  /** The task needs an approval it does not have. */
  waiting: boolean;
}

export interface ScheduleCalendarWindow {
  windowId: string;
  siteId: string;
  siteName: string;
  name: string;
  purpose: string;
  enabled: boolean;
  start: string;
  end: string;
}

export interface ScheduleCalendar {
  entries: ScheduleCalendarEntry[];
  windows: ScheduleCalendarWindow[];
}

/** One event the log collector gathered from a device (ADR-0060). */
export interface CollectedLogEvent {
  time: string;
  /** For example "windows.security", "linux.journal", "linux.auth". */
  source: string;
  level: "debug" | "info" | "warn" | "error";
  id?: string;
  message: string;
  fields?: Record<string, string>;
  /** Command lines and script text: sent only to holders of log.view_sensitive. */
  sensitive?: Record<string, string>;
  /** Why EasyRMM itself made the change this event records: such an event opens no alert (ADR-0060, Detections). */
  cause?: string;
}

/** A read of a device's collected events, newest first. */
export interface CollectedLogPage {
  items: CollectedLogEvent[];
  /** Older events exist in the range; `next` continues from there (pass it as `until`). */
  more: boolean;
  next?: string;
  /** The read stopped before covering the range; narrow it. */
  truncated: boolean;
  canSeeSensitive: boolean;
  sources: string[];
}

/** What a device logged in one hour, by source and level. */
export interface CollectedLogBucket {
  hour: string;
  source: string;
  level: string;
  events: number;
  bytes: number;
}

/** How logging stands on a device (ADR-0060, Status): the last run of Configure logging and the authentication log's file source. */
export interface CollectedLogStatus {
  reportedAt?: string;
  configure?: { mode: "configured" | "undone"; at: string; items: { id: string; status: string; detail?: string }[] };
  file?: { state: "reading" | "not_needed" | "missing"; detail?: string };
  /** Set only where collection is on and cannot run on the device. */
  collection?: { state: "unavailable"; detail?: string };
  /** The collector's own account: each source's newest event and how late it was written, reader failures (gaps), and blocks dropped for want of room. */
  sources?: { source: string; lastEvent: string; delaySeconds: number; events: number }[];
  readers?: { reader: string; failures: number }[];
  dropped?: number;
}

export interface CollectedLogTimeline {
  since: string;
  until: string;
  buckets: CollectedLogBucket[];
}

/** An event found by a search of many devices, with where it came from (ADR-0060, Searching and viewing). */
export interface FleetLogEvent extends CollectedLogEvent {
  deviceId: string;
  deviceName: string;
  organizationId: string;
  organizationName: string;
  siteId: string;
  siteName: string;
}

/** What a search of many devices asks for: every field but the range is optional. */
export interface LogSearchQuery {
  since: string;
  until: string;
  organizations?: string[];
  sites?: string[];
  devices?: string[];
  sources?: string[];
  /** "windows" or "linux". */
  os?: string;
  /** Applications the collector found, such as nginx or iis. */
  apps?: string[];
  codes?: string[];
  levels?: Array<CollectedLogEvent["level"]>;
  user?: string;
  address?: string;
  process?: string;
  hash?: string;
  service?: string;
  /** Text in any field the caller may see. */
  q?: string;
}

export type LogSearchStatus = "running" | "done" | "failed" | "canceled";

/** A search of many devices: while it runs its progress, and its kept results (for an hour) a page at a time. */
export interface LogSearch {
  id: string;
  status: LogSearchStatus;
  query: LogSearchQuery;
  startedAt: string;
  finishedAt?: string;
  blocksDone: number;
  blocksTotal: number;
  /** How far back the search got. */
  reached?: string;
  /** How many events are kept. */
  total: number;
  /** The range held more matching events than are kept: narrow the search. */
  more: boolean;
  /** The search stopped before covering the range. */
  truncated: boolean;
  items: FleetLogEvent[];
  offset: number;
  error?: string;
  expiresAt?: string;
}

/** Charts and facets of the logging module (ADR-0060 amendment): GET /logs/overview. */
export interface LogOverview {
  since: string;
  until: string;
  bucket: "hour" | "day";
  total: number;
  bytes: number;
  series: Array<{ time: string; level: CollectedLogEvent["level"]; events: number }>;
  levels: Partial<Record<CollectedLogEvent["level"], number>>;
  sources: Array<{ source: string; os?: string; app?: string; events: number; bytes: number; errors: number; devices: number }>;
  apps: Array<{ app: string; os: string[]; sources: string[]; events: number; errors: number; warnings: number; devices: number }>;
  devices: Array<{ deviceId: string; name?: string; events: number; errors: number; warnings: number }>;
  codes: Array<{ code: string; events: number }>;
  codesSkipped?: boolean;
}

// Agent settings (ADR-0058, slice 3): GET {scope}/agent-settings.
export type AgentSettingScope = "platform" | "organization" | "site" | "device";

export interface AgentSettingSource {
  scope: AgentSettingScope;
  id?: string;
  name?: string;
}

/** A whole number, or for a document key its object (null while nothing is set). */
export type AgentSettingValue = number | Record<string, unknown> | null;

export interface AgentSettingEntry {
  key: string;
  title: string;
  description: string;
  /** A document key ("json", the log sources) holds an object, not a whole number. */
  type: "integer" | "json";
  min: number;
  max: number;
  default: number | null;
  /** The value set at this scope; null when it inherits. */
  set: { value: AgentSettingValue; enforced: boolean; setBy: string; updatedAt: string; inEffect: boolean } | null;
  inherited: { value: AgentSettingValue; from: AgentSettingSource | null };
  enforcedBy: AgentSettingSource | null;
  effective: { value: AgentSettingValue; from: AgentSettingSource | null; raised: boolean };
  canWrite: boolean;
  canEnforce: boolean;
  permission: string;
}

/** Where a device's settings document stands; "none" is a device that takes settings and has had nothing issued. */
export type AgentDocumentState = "applied" | "waiting" | "pending" | "not_applied" | "unsupported" | "none";

export interface AgentSettingsDocument {
  state: AgentDocumentState;
  version: number;
  appliedVersion: number;
  issuedAt: string | null;
  appliedAt: string | null;
  notAppliedHeartbeats: number;
  problems: Record<string, string>;
}

export interface AgentSettingsListing {
  scope: AgentSettingScope;
  id?: string;
  name?: string;
  limits: { minHeartbeatSeconds: number };
  items: AgentSettingEntry[];
  device?: { heartbeatSeconds: number; onlineUntil: string | null };
  document?: AgentSettingsDocument;
}

export interface AgentSettingsProblemDevice {
  id: string;
  name: string;
  organizationId: string;
  organizationName: string;
  agentVersion: string;
  notAppliedHeartbeats: number;
}

export interface AgentSettingsProblems {
  unsupported: AgentSettingsProblemDevice[];
  notApplied: AgentSettingsProblemDevice[];
}

/** ADR-0052: the host updater's status, as the Deployment page shows it (GET /updater/status). */
export interface UpdaterAttempt {
  id: string;
  action: "upgrade" | "rollback";
  by: string;
  from?: string;
  to?: string;
  step: string;
  result: "running" | "succeeded" | "failed" | string;
  reason?: string;
  started: string;
  ended?: string;
}

export interface UpdaterStatus {
  installed: boolean;
  /** The hold file exists: the server answers its health check and nothing else. */
  held: boolean;
  /** This server's own version. */
  version: string;
  /** The console can ask the updater for an upgrade or a rollback. */
  requestsEnabled: boolean;
  running?: string;
  previous?: string;
  channel?: string;
  attempt?: UpdaterAttempt;
  rollback?: {
    to: string;
    since: string;
    until: string;
    /** Why a rollback would strand agents (a signing key, name or certificate authority made after the backup). Empty when it would not. */
    blocked?: string[];
  };
  needsRoom?: { version: string; short: number; path: string };
  cutShort?: { version: string; times: number; last: string };
  updated?: string;
  /** What became of the console's last request to the updater. */
  request?: UpdaterRequest;
  /** What the channel offers, as the updater last saw it. */
  releases?: UpdaterReleases;
}

export interface UpdaterRequest {
  id: string;
  action: "upgrade" | "rollback" | "check";
  version?: string;
  by: string;
  /** waiting: the updater has not started it; refused: see reason; done: an attempt, if one began, is in the status. */
  state: "waiting" | "refused" | "done";
  reason?: string;
  at: string;
}

export interface UpdaterRelease {
  version: string;
  kind: string;
  relation: "newer" | "running" | "older";
  verified: boolean;
  problem?: string;
  commit?: string;
  /** Plain text from the release page; never render it as HTML. */
  notes?: string;
  failed?: boolean;
  /** A required upgrade stop to install first. */
  stop?: string;
}

export interface UpdaterReleases {
  checked: string;
  channel: string;
  running?: string;
  releases: UpdaterRelease[];
  error?: string;
}

// WinRM module (winrm.status, winrm.enable, winrm.disable)

export interface WinrmServiceInfo {
  state: string;
  startType: string;
}

export interface WinrmListener {
  address: string;
  transport: string;
  port: number;
  hostname: string;
  enabled: boolean;
  certThumbprint: string;
}

export interface WinrmFirewallRule {
  name: string;
  enabled: boolean;
  direction: string;
  action: string;
  port: string;
  profile: string;
}

export interface WinrmStatus {
  service: WinrmServiceInfo;
  listeners: WinrmListener[];
  auth: Record<string, boolean>;
  config: Record<string, unknown>;
  firewall: WinrmFirewallRule[];
}

export interface WinrmEnableResult {
  summary: string;
  transport: string;
  port: number;
  steps: string[];
}

export interface WinrmDisableResult {
  summary: string;
  steps: string[];
}

// Windows Firewall module (ADR-0089): windows_firewall.* actions, templates and drift

export interface FirewallProfile {
  name: string;
  enabled: boolean;
  defaultInboundAction: string;
  defaultOutboundAction: string;
  logAllowed: boolean;
  logBlocked: boolean;
  logFileName: string;
  logMaxSizeKb: number;
  /** Group Policy turned local rules off on this profile: a rule made here does nothing there. */
  localRulesIgnored?: boolean;
}

export interface FirewallStatus {
  profiles: FirewallProfile[];
  rules: { total: number; enabled: number; inbound: number; outbound: number; local?: number; policy?: number };
}

export interface FirewallRule {
  name: string;
  displayName: string;
  description: string;
  group: string;
  direction: string;
  action: string;
  enabled: boolean;
  /** Comma-separated profiles, or "Any". */
  profile: string;
  protocol: string;
  localPort: string;
  remotePort: string;
  program: string;
  remoteAddress: string;
  /** Where the rule comes from: Local, GroupPolicy, Dynamic, Generated or Hardcoded. */
  store?: string;
  /** The policy object, when store is GroupPolicy. */
  gpo?: string;
  /** easyrmm, policy or other. */
  owner?: string;
  /** False when the module does not change this rule; why says why. */
  editable?: boolean;
  /** A rule EasyRMM did not add: a change to it is armed on the computer first and goes back after 3 minutes unless it is kept. */
  viaChange?: boolean;
  why?: string;
  /** Left out when at the default (Any, no service, Block). */
  localAddress?: string;
  service?: string;
  interfaceType?: string;
  interfaceAlias?: string;
  icmpType?: string;
  edgeTraversalPolicy?: string;
}

export interface FirewallRules {
  total: number;
  returned: number;
  truncated: boolean;
  /** Where this page starts; ask for the next with offset = offset + returned. */
  offset?: number;
  rules: FirewallRule[];
}

/** windows_firewall.choices: what the computer offers for the service and interface drop-downs. */
export interface FirewallChoices {
  services: { name: string; displayName: string; path: string }[];
  adapters: { name: string; description: string; status: string }[];
  /** The ports the computer really uses for Remote Desktop and OpenSSH Server; empty when it does not say (missing in a read older than rc.24). */
  rdpPorts?: string[];
  sshPorts?: string[];
  truncated: boolean;
}

/** windows_firewall.programs: the installed programs (the computer's Uninstall keys), one page. */
export interface FirewallPrograms {
  total: number;
  returned: number;
  truncated: boolean;
  offset: number;
  programs: { name: string; publisher: string; version: string; installLocation: string; executable: string }[];
}

/** windows_firewall.program_files: the .exe files under a folder (three levels, 200 at most). */
export interface FirewallProgramFiles {
  folder: string;
  truncated: boolean;
  files: { name: string; path: string; size: number }[];
}

/** windows_firewall.browse: folders and .exe files of one local folder; the local disks when no path is sent. */
export interface FirewallBrowse {
  path: string;
  parent: string;
  truncated: boolean;
  entries: { name: string; path: string; kind: "folder" | "file"; size: number }[];
}

/** What a firewall write answers. ruleId is the rule's Name on the computer, for the next call. */
export interface FirewallChanged {
  summary: string;
  name: string;
  ruleId?: string;
}

export interface FirewallTemplate {
  id: string;
  organizationId: string;
  name: string;
  description: string;
  preset: string;
  profiles: Record<string, { enabled?: boolean; defaultInboundAction?: string; defaultOutboundAction?: string }>;
  rules: { ensure: "present" | "absent"; displayName: string; direction?: string; action?: string }[];
  createdAt: string;
  updatedAt: string;
}

export interface FirewallFinding {
  kind: "missing" | "mismatch" | "forbidden" | "profile";
  subject: string;
  detail: string;
}

export interface FirewallDrift {
  deviceId: string;
  templateId: string | null;
  templateName: string;
  status: "compliant" | "drifted" | "unchecked";
  incomplete: boolean;
  findings: FirewallFinding[];
  checkedAt: string | null;
}

// ---------------------------------------------------------------------------------------------
// Inventory history (what changed when)
// ---------------------------------------------------------------------------------------------

export type InventoryChangeCategory = "hardware" | "software" | "os" | "network";

/** One field that changed in a device's inventory; oldValue is null when it was added, newValue when it was removed. */
export interface InventoryChange {
  at: string;
  category: InventoryChangeCategory;
  field: string;
  oldValue: string | null;
  newValue: string | null;
}

// ---------------------------------------------------------------------------------------------
// Patching bulk operations
// ---------------------------------------------------------------------------------------------

/** What a bulk update action or bulk tag change did, one entry per update or device. */
export interface PatchBulkOutcome {
  succeeded: number;
  failed: number;
  results: { id: string; ok: boolean; message?: string }[];
}

/** The filters a scheduled report runs with; the organization and site are the schedule's. */
export interface ScheduledReportParams {
  platform?: string;
  q?: string;
  days?: number;
  offlineDays?: number;
  diskPercent?: number;
  severity?: string;
  compliance?: string;
  posture?: string;
  warranty?: string;
  support?: string;
  breakdown?: string;
}

/** A report mailed on a schedule; it runs with the permissions of the user who saved it. */
export interface ScheduledReport {
  id: string;
  organizationId: string;
  organizationName: string;
  siteId: string | null;
  siteName: string;
  name: string;
  reportName: ReportName;
  params: ScheduledReportParams;
  schedule: TaskSchedule;
  timezone: string;
  recipients: string[];
  format: "csv" | "html";
  enabled: boolean;
  createdByEmail: string;
  nextRunAt: string | null;
  lastRunAt: string | null;
  lastStatus: "" | "sent" | "failed";
  lastDetail: string;
}

export interface ScheduledReportInput {
  organizationId: string;
  siteId: string | null;
  name: string;
  reportName: ReportName;
  params: ScheduledReportParams;
  schedule: TaskSchedule;
  recipients: string[];
  format: "csv" | "html";
  enabled: boolean;
}

/**
 * Where a catalog package comes from (ADR-0028): winget and choco on Windows, apt and dnf on Linux, or an
 * installer uploaded to the server (ADR-0092).
 */
export type SoftwareSource = "winget" | "choco" | "apt" | "dnf" | "private" | "office";

/** The kind of installer a private package is. */
export type InstallerType = "msi" | "msix" | "exe" | "deb" | "rpm";

/** A package in an organization's software catalog. */
export interface CatalogEntry {
  id: string;
  organizationId: string;
  name: string;
  identifier: string;
  source: SoftwareSource;
  versionConstraint: string;
  /** Notes for technicians; policy runs never execute them. */
  installCommand: string;
  uninstallCommand: string;
  notes: string;
  enabled: boolean;
  /** A private package's file: its size in bytes, SHA-256 and installer type. */
  fileSize?: number;
  sha256?: string;
  installerType?: InstallerType;
  /** A private package's install settings (ADR-0119): the installer's arguments, an .exe's uninstall command and the detection rule. */
  installArgs?: string;
  uninstallRun?: string;
  /** Absent: the program name in the device's inventory. */
  detectKind?: DetectKind;
  detectValue?: string;
  /** Who signed a Windows installer, and how far that was checked. */
  signerState?: "signed" | "signer_read" | "unsigned" | "invalid" | "unknown";
  signerName?: string;
  /** This private .exe is the organization's Office Deployment Tool, the offline fallback of an Office install. */
  officeOdt?: boolean;
  /** A saved Office choice (source "office"). It never carries closeApps or removeOld. */
  officeConfig?: OfficeRequest;
  createdAt: string;
  updatedAt: string;
}

/** The metadata sent with a private package's file (POST /software/packages). */
export interface PackageUploadMeta {
  organizationId: string;
  name: string;
  identifier: string;
  version: string;
  notes: string;
  /** The file's SHA-256 as the uploader knows it; the server refuses a file that does not match. */
  sha256: string;
  /** Flags an .exe as the organization's Office Deployment Tool. */
  officeOdt?: boolean;
  installArgs?: string;
  uninstallRun?: string;
  detectKind?: DetectKind | "program";
  detectValue?: string;
}

export type DetectKind = "file" | "registry" | "msix";

/** POST /software/packages/{id}/deploy: exactly one of deviceIds, siteId and groupId. */
export interface PackageDeployInput {
  action: SoftwareVerb;
  deviceIds?: string[];
  siteId?: string;
  groupId?: string;
  timeoutSeconds?: number;
  waitHours?: number;
}

export interface PackageDeployResult {
  jobs: string[];
  devices: number;
  skipped: { deviceId: string; name: string; reason: "unsupported_platform" | "no_agent" | "agent_too_old" | "no_permission" }[];
}

/** One device's latest job of a private package (GET /software/packages/{id}/deployments). */
export interface PackageDeployment {
  deviceId: string;
  deviceName: string;
  siteName: string;
  status: "installed" | "removed" | "failed" | "pending" | "unavailable" | "canceled";
  action: SoftwareVerb;
  exitCode: number | null;
  error?: string;
  jobId: string;
  createdAt: string;
  finishedAt: string | null;
}

export interface CatalogEntryInput {
  organizationId: string;
  name: string;
  identifier: string;
  source: SoftwareSource;
  versionConstraint: string;
  installCommand: string;
  uninstallCommand: string;
  notes: string;
  enabled: boolean;
  /** The Office choice to save (source "office"); the identifier is then the name given to it. */
  office?: OfficeRequest;
  /** A private entry's install settings; absent keeps what it has. */
  installArgs?: string;
  uninstallRun?: string;
  detectKind?: DetectKind | "program";
  detectValue?: string;
}

export type SoftwarePolicyScope = "org" | "site" | "group";
export type SoftwarePolicyAction = "install" | "remove" | "update";

/** A rule that installs, updates or removes a catalog entry on the devices of a scope. */
export interface SoftwarePolicy {
  id: string;
  organizationId: string;
  catalogEntryId: string;
  entryName: string;
  identifier: string;
  source: SoftwareSource;
  entryEnabled: boolean;
  scope: SoftwarePolicyScope;
  siteId: string | null;
  siteName: string;
  groupId: string | null;
  groupName: string;
  action: SoftwarePolicyAction;
  enabled: boolean;
  /** Installs the package on a computer of the scope when it checks in and lacks it. */
  autoInstall: boolean;
  lastAppliedAt: string | null;
  lastAppliedDevices: number | null;
}

export interface SoftwarePolicyInput {
  catalogEntryId: string;
  scope: SoftwarePolicyScope;
  siteId: string | null;
  groupId: string | null;
  action: SoftwarePolicyAction;
  enabled: boolean;
  autoInstall?: boolean;
}

export interface SoftwareApplyResult {
  devices: number;
  compliant: number;
  /** Office computers left out because their last unattended run was refused or is still going. */
  blocked?: number;
  jobs: { jobId: string; action: string; devices: number }[];
}

/** How one policy stands for one device. */
export interface DeviceSoftwarePolicy {
  policyId: string;
  entryName: string;
  identifier: string;
  source: SoftwareSource;
  scope: SoftwarePolicyScope;
  action: SoftwarePolicyAction;
  status: "compliant" | "pending" | "unknown" | "disabled" | "blocked";
  lastAppliedAt: string | null;
  /** Why an Office computer is blocked. */
  note?: string;
}

// Linux firewall management (ADR-0090).

export type LinuxFirewallBackend = "nftables" | "iptables" | "ufw" | "firewalld";

export interface LinuxFirewallRule {
  action: "allow" | "deny" | "reject" | "limit";
  direction: "in" | "out";
  protocol: "tcp" | "udp" | "any" | "icmp" | "icmpv6";
  port?: string;
  address?: string;
  zone?: string;
  comment?: string;
  /** Empty is both IPv4 and IPv6. */
  family?: "" | "ipv4" | "ipv6";
  /** A network interface of the computer (nftables, iptables, ufw). */
  interface?: string;
  /** A firewalld service or a ufw application profile; the rule then has no protocol or port. */
  service?: string;
  icmpType?: string;
}

export interface LinuxFirewallTemplate {
  id: string;
  organizationId: string;
  name: string;
  backend: LinuxFirewallBackend;
  rules: LinuxFirewallRule[];
  createdAt: string;
}

export interface LinuxFirewallDriftItem {
  index: number;
  present: boolean;
  error?: string;
}

/** A rule EasyRMM added that the template no longer holds; `kept` says why it must stay, empty when it may go. */
export interface LinuxFirewallExtraRule {
  key: string;
  raw: string;
  kept: string;
}

export interface LinuxFirewallDrift {
  status: "in_sync" | "drifted";
  missing: number;
  items: LinuxFirewallDriftItem[];
  extras: string[];
  checkedAt: string;
  /** The last preview of the extras, or what a removal left. */
  extraRules: LinuxFirewallExtraRule[];
  /** When the preview was made; null once anything else ran. */
  previewedAt: string | null;
  /** A removal that has not been kept puts its rules back at this time. */
  revertDeadline: string | null;
}

export interface LinuxFirewallState {
  deviceId: string;
  known: boolean;
  backend: LinuxFirewallBackend | "none" | "unknown";
  layer: string;
  active: boolean;
  version: string;
  persistent: boolean | null;
  available: string[];
  checkedAt: string | null;
  template: LinuxFirewallTemplate | null;
  drift: LinuxFirewallDrift | null;
  canChange: boolean;
}

export interface LinuxFirewallRuleEntry {
  id: string;
  section: string;
  raw: string;
  /** The server read the rule into the form's fields; `why` says what the form cannot show when it did not. */
  editable?: boolean;
  fields?: LinuxFirewallRule;
  why?: string;
  /** easyrmm, policy or other. */
  owner?: "easyrmm" | "policy" | "other";
}

export interface LinuxFirewallZone {
  name: string;
  default: boolean;
  active: boolean;
}

export interface LinuxFirewallInterface {
  name: string;
  state: string;
  addresses: string[];
}

export interface LinuxFirewallRules {
  deviceId: string;
  backend: LinuxFirewallState["backend"];
  rules: LinuxFirewallRuleEntry[];
  chains: { name: string; table: string; policy: string }[];
  appProfiles: string[];
  listedAt: string | null;
  /** What the computer offers for the form's drop-downs. */
  zones?: LinuxFirewallZone[];
  services?: string[];
  interfaces?: LinuxFirewallInterface[];
  /** The ports sshd really uses on the computer; empty when it has none. */
  sshPorts?: string[];
}

/** One key of the server's job-signing ring (ADR-0057). The seed is never sent. */
export interface JobKey {
  generation: number;
  /** The key's public half, shortened the way agents print it. */
  fingerprint: string;
  reason: "initial" | "planned" | "moving" | "compromised" | "lost_replacement";
  createdAt: string;
  cutOverAt?: string;
  compromisedAt?: string;
  lostAt?: string;
  seedDeletedAt?: string;
  /** The server still holds the seed and can sign with it. */
  held: boolean;
}

/** A running server of the deployment, as the ring sees it. */
export interface JobKeyServer {
  id: string;
  version: string;
  startedAt: string;
  reloadedAt: string;
  held: boolean;
}

/** The host updater's report of the last replacement of the patching engine's credentials. */
export interface EngineCredentialsResult {
  id: string;
  op: "replace" | "rollback" | "finish";
  by: string;
  statements: boolean;
  keyRing: boolean;
  step: string;
  result: "running" | "replaced" | "failed" | "rolled-back" | "finished";
  reason?: string;
  started: string;
  ended?: string | null;
  /** The old credentials are still on the host: finish or roll back. */
  kept: boolean;
}

/** GET /settings/incident/engine-credentials: replacing the patching engine's statements key and key ring. */
export interface EngineCredentialsStatus {
  /** The host updater takes requests from the console. */
  available: boolean;
  requestId?: string;
  last?: EngineCredentialsResult | null;
}

/** GET /settings/incident/remote-keys: the replacement of MeshCentral's keys. */
export interface RemoteKeysStatus {
  /** A replacement waits to be finished or rolled back. */
  pending: boolean;
  replacedAt?: string | null;
  /** The server's control connection to MeshCentral is open, which proves it accepts the keys. */
  connected: boolean;
}

/** GET /settings/incident/authority: the replacement of EasyRMM's own certificate authority. */
export interface AuthorityStatus {
  phase: "none" | "both" | "switched";
  beganAt?: string;
  /** SHA-256 fingerprints (hex) of the old and the new authority. */
  old?: string;
  new?: string;
  /** Agents seen in the last 30 days, by the authorities they trust. */
  agents: { oldOnly: number; both: number; newOnly: number; notReporting: number; other: number };
  total: number;
  /** The server has to restart before it serves what was just chosen. */
  restartPending: boolean;
  /** EasyPatch agents that hold a private authority, by the one they hold. They move by themselves once the new one is served. */
  patch: { old: number; new: number; other: number };
  /** After Finish: the old authority is being taken out of the agents' trust. */
  removal?: { old: string; at: string; remaining: number; total: number };
}

/** Where a device stands in the ring (ADR-0057, Console). */
export type JobKeyDeviceState = "current" | "moving" | "older" | "needs_repin" | "unknown" | "not_reporting" | "cannot_follow";

export interface JobKeyStateCount {
  state: JobKeyDeviceState;
  devices: number;
  /** Of those devices, how many are not connected now. */
  offline: number;
}

/** One row of GET /settings/job-key/devices. */
export interface JobKeyDevice {
  id: string;
  name: string;
  organization: string;
  state: JobKeyDeviceState;
  online: boolean;
  lastSeenAt?: string;
  reportedAt?: string;
  /** The generations of the keys its agent reports. */
  generations: number[];
}

export interface JobKeyDevices {
  counts: JobKeyStateCount[];
  devices: JobKeyDevice[];
}

/** GET /devices/:id/job-key: how to give a device's agent the key by hand. */
export interface DeviceJobKey {
  state: JobKeyDeviceState;
  needed: boolean;
  generation: number;
  fingerprint: string;
  /** Empty unless needed. */
  command: string;
  force: boolean;
  unknownKeys: string[];
  reasons: string[];
  platform: string;
  online: boolean;
  canTerminal: boolean;
  siteId: string;
}

/** GET /settings/job-key. */
export interface JobKeyStatus {
  /** Devices by state. */
  deviceStates?: JobKeyStateCount[];
  /** The generation of the key every device is moved to first. */
  floor: number;
  keys: JobKey[];
  servers: JobKeyServer[];
  /** The planned or moving rotation under way, if any. */
  rotation?: {
    generation: number;
    reason: "planned" | "moving";
    startedAt: string;
    mayFinishAt: string;
    /** Enrolled devices whose report already has the new key, out of all enrolled devices. */
    devicesReporting: number;
    devicesTotal: number;
  };
}

/** ADR-0097: the host watchdog, as the Updates page shows it (GET /updater/watchdog). */
export interface WatchdogEvent {
  id: number;
  at: string;
  kind: string;
  severity: "info" | "warning" | "critical";
  service?: string;
  summary: string;
  recovery: boolean;
  acknowledgedAt?: string;
}

export interface WatchdogView {
  /** The watchdog on the host has reported. */
  available: boolean;
  lastRun?: string;
  requestsEnabled: boolean;
  settings: {
    restart: boolean;
    reboot: boolean;
    check: boolean;
    heartbeatConfigured: boolean;
    heartbeatHost?: string;
    updatedAt?: string;
    updatedBy?: string;
  };
  /** What the host reports in force; it differs from the settings until the host has applied a change. */
  applied?: { restart: boolean; reboot: boolean; check: boolean };
  readOnly: boolean;
  checksums?: string;
  /** Recoveries nobody has acknowledged. */
  banner: WatchdogEvent[];
  events: WatchdogEvent[];
  heartbeat: { at?: string; ok: boolean; error?: string };
}

// ---- Microsoft Office install (ADR-0105; contract in server/internal/office) ----

export type OfficeFamily = "m365" | "ltsc2024" | "ltsc2021";
export type OfficeLicensing = "signin" | "volume";
export type OfficeRole = "suite" | "visio" | "project";
export type OfficeAction = "install" | "update" | "uninstall" | "repair" | "change_channel";
/** none keeps other Office; msi is RemoveMSI (2016 and older); c2r is Remove All (Click-to-Run); both does both. */
export type OfficeRemoveOld = "none" | "msi" | "c2r" | "both";
export type OfficeActivationMode = "signin" | "kms";

export interface OfficeFamilyInfo {
  id: OfficeFamily;
  name: string;
  description: string;
  licensing: OfficeLicensing;
  defaultChannel: string;
  /** Shared computer activation applies (Microsoft 365 Apps only). */
  supportsShared: boolean;
  /** The family has EEA "no Teams" product IDs. */
  eea: boolean;
}

export interface OfficeProduct {
  /** The Office Deployment Tool product ID. */
  id: string;
  name: string;
  family: OfficeFamily;
  role: OfficeRole;
  licensing: OfficeLicensing;
  edition?: string;
  /** The ID the server uses when the EEA option is on. */
  eeaId?: string;
}

export interface OfficeBuild {
  version: string;
  releaseVersion?: string;
  /** YYYY-MM-DD. */
  availableOn?: string;
}

export interface OfficeChannel {
  id: string;
  name: string;
  description: string;
  preview?: boolean;
  families: OfficeFamily[];
  latestVersion?: string;
  /** Empty when the release list is not available: offer "Newest" only. */
  builds: OfficeBuild[];
}

export interface OfficeLanguage {
  /** Culture code, lower case, for example en-us. */
  id: string;
  name: string;
  /** Not available in Visio or Project. */
  noAddon?: boolean;
}

export interface OfficeExcludeApp {
  id: string;
  name: string;
}

export interface OfficeRemoveOption {
  id: OfficeRemoveOld;
  name: string;
  description: string;
}

/** GET /api/v1/software/office/options (software.view). */
export interface OfficeOptions {
  families: OfficeFamilyInfo[];
  products: OfficeProduct[];
  channels: OfficeChannel[];
  languages: OfficeLanguage[];
  excludeApps: { family: OfficeFamily; apps: OfficeExcludeApp[] }[];
  removeOld: OfficeRemoveOption[];
  maxLanguages: number;
  defaultKmsPort: number;
  /** When the build list was read (RFC 3339); empty when the embedded fallback is in use. */
  feedAsOf: string;
  feedStale: boolean;
}

export interface OfficeActivation {
  mode: OfficeActivationMode;
  /** Host name or IPv4 address; empty finds the KMS host through DNS. */
  kmsHost?: string;
  /** 1 to 65535; 0 or absent is 1688. */
  kmsPort?: number;
  /** The catalog entry the choices came from. */
  savedFrom?: string;
}

/** The `office` object of a software job with manager "office". */
export interface OfficeRequest {
  products: string[];
  channel?: string;
  /** Empty is the newest; otherwise 16.0.NNNNN.NNNNN from the options list. */
  version?: string;
  edition?: "32" | "64";
  languages?: string[];
  excludeApps?: string[];
  /** EEA or Switzerland, no Teams: the server swaps in the EEA product ID. */
  eea?: boolean;
  removeOld?: OfficeRemoveOld;
  /** Closes open Office apps; unsaved work is lost. Never saved in a package. */
  closeApps?: boolean;
  /** Shared computer activation (Microsoft 365 Apps only). */
  shared?: boolean;
  activation: OfficeActivation;
  acceptEula?: boolean;
  /** Where a computer gets the Office Deployment Tool. Empty: Microsoft first, the uploaded tool if that fails. */
  odtSource?: "uploaded";
  /** Where the Office files come from: empty or "microsoft" is Microsoft's CDN, "easyrmm" the copy the server keeps. Only an install uses it. */
  source?: OfficeFilesSource;
}

export type OfficeFilesSource = "microsoft" | "easyrmm";

/** How far the server's copy of an Office build's files is (the "From EasyRMM" source). */
export interface OfficePayloadStatus {
  state: "queued" | "downloading" | "ready" | "failed";
  build: string;
  totalBytes: number;
  doneBytes: number;
  error?: string;
}

/** A saved Office choice for a scope, installed by hand or on new computers' check-in. */
export interface OfficeDeployment {
  id: string;
  organizationId: string;
  name: string;
  scope: SoftwarePolicyScope;
  siteId: string | null;
  siteName: string;
  groupId: string | null;
  groupName: string;
  config: OfficeRequest;
  source: OfficeFilesSource;
  autoInstall: boolean;
  enabled: boolean;
  /** The published KMS client key of each volume product (not a secret). */
  kmsKeys?: Record<string, string>;
  lastInstalledAt: string | null;
  lastInstalledDevices: number | null;
  payload?: OfficePayloadStatus;
}

export interface OfficeDeploymentInput {
  organizationId?: string;
  name: string;
  scope: SoftwarePolicyScope;
  siteId: string | null;
  groupId: string | null;
  config: OfficeRequest;
  autoInstall: boolean;
  enabled?: boolean;
}

/** One computer of a deployment's scope. */
export interface OfficeDeploymentDevice {
  deviceId: string;
  name: string;
  siteId: string;
  status: "compliant" | "pending" | "blocked";
  note?: string;
  attempts: number;
  nextAttemptAt: string | null;
  lastAttemptAt: string | null;
  running: boolean;
}

export interface OfficeInstallResult {
  devices: number;
  compliant: number;
  blocked: number;
  jobId: string | null;
}

/** One line of a scope's install-on-check-in list. */
export interface AutoInstallItem {
  kind: "policy" | "office";
  id: string;
  name: string;
  source: string;
  scope: SoftwarePolicyScope;
  siteName: string;
  groupName: string;
  /** Defined at a wider scope than the one asked about. */
  inherited: boolean;
  /** False for the entry that opts out of a wider scope's install. */
  installs: boolean;
  overrides?: SoftwarePolicyScope;
}

/** The body of POST /api/v1/software/jobs for Office. */
export interface OfficeSoftwareInput {
  deviceIds: string[];
  manager: "office";
  action: OfficeAction;
  /** The first product ID. */
  package: string;
  office: OfficeRequest;
  timeoutSeconds: number;
  waitHours: number;
}

/** A support-matrix answer for one computer (the wizard shows it before anything is sent). */
export interface OfficeSupportVerdict {
  allowed: boolean;
  /** One sentence when refused. */
  reason?: string;
  /** A warning on an allowed install. */
  note?: string;
}

/** One computer's answer from POST /api/v1/jobs/software/office-check: would the job be accepted there. */
export interface OfficeDeviceVerdict {
  deviceId: string;
  name: string;
  allowed: boolean;
  /** One sentence when refused. */
  reason?: string;
  /** A warning on an allowed computer. */
  note?: string;
}

/** One package in a package search (ADR-0106). Every source and route gives this shape. */
export interface PackageSearchResult {
  /** The package ID to put in the field. */
  id: string;
  /** Display name; the ID when the source has none. */
  name: string;
  version: string;
  publisher: string;
  /** One line, 200 characters at most. Untrusted text: render as text. */
  summary: string;
  source: PackageSearchSource;
}

export type PackageSearchSource = "choco" | "winget" | "apt" | "dnf";

/**
 * GET /api/v1/software/package-search?source=&q=&deviceId= (software.manage). q is 2 to 64 characters.
 * Rejected with 422 when q is not valid, 429 with Retry-After when searching too fast, 503 (code search_unavailable)
 * when the server's lookup fails: keep the typed value then. At most 25 results.
 */
export interface PackageSearchResponse {
  results: PackageSearchResult[];
  /** "index" is the server's own lookup, "device" a search on a computer. */
  via: "index" | "device";
  /** More matched than the 25 shown. */
  truncated: boolean;
  /** The instance switch is off: no results; offer only a search on a computer, and say why (note). */
  disabled: boolean;
  /** A sentence for people, or empty. Show it under the list. */
  note: string;
  /** For a search on a computer: the computer that answered. */
  deviceId?: string;
  deviceName?: string;
  /** For an answer from the index (ADR-0112): when the server last loaded it (RFC 3339), and the OS release it was for. */
  indexedAt?: string;
  release?: string;
}

/** One index of the server's package index (ADR-0112): a package source and an OS release ("all" for winget and choco). */
export interface PackageIndexEntry {
  source: PackageSearchSource;
  release: string;
  rows: number;
  fetchedAt?: string;
  checkedAt?: string;
  /** Why the last run failed; empty when it did not. The last good rows are still searched. */
  error?: string;
}

/** GET /api/v1/software/package-index (software.manage); POST .../refresh answers 202 {started: true}. */
export interface PackageIndexStatus {
  /** False when the instance switch for lookups from the server is off: no refresh. */
  enabled: boolean;
  refreshing: boolean;
  indexes: PackageIndexEntry[];
}

/** GET and PUT /api/v1/settings/package-search (settings.manage). */
export interface PackageSearchSetting {
  enabled: boolean;
}

// WinUtil items on a Windows computer (ADR-0109): the pinned upstream catalog, and what the last run left of each item.
export type WinUtilTab = "tweaks" | "toggles" | "features" | "fixes" | "debloat" | "dns";
export type WinUtilKind = "tweak" | "toggle" | "combo" | "feature" | "fix" | "appx" | "dns";
export type WinUtilAction = "apply" | "undo" | "check";
export type WinUtilItemState = "on" | "off" | "mixed" | "unknown" | "failed";

export interface WinUtilItem {
  key: string;
  label: string;
  description: string;
  group: string;
  tab: WinUtilTab;
  kind: WinUtilKind;
  link?: string;
  choices?: { name: string; description?: string }[];
  reversible: boolean;
  partial?: boolean;
  checkable: boolean;
  needsUser?: boolean;
  needsReboot?: boolean;
  needsInternet?: boolean;
  caution?: boolean;
  dangerous?: boolean;
  warning?: string;
  servers: boolean;
  presets?: string[];
}

export interface WinUtilApp {
  key: string;
  name: string;
  description: string;
  category: string;
  choco?: string;
  winget?: string;
  link?: string;
  foss: boolean;
}

export interface WinUtilCatalog {
  catalog: string;
  commit: string;
  items: WinUtilItem[];
  apps: WinUtilApp[];
  omitted: { key: string; label: string; reason: string }[];
  presets: Record<string, string[]>;
  tabs: { id: WinUtilTab; label: string }[];
}

export interface WinUtilItemRow {
  key: string;
  state: WinUtilItemState;
  choice?: string;
  applied: boolean;
  lastAction: WinUtilAction;
  message?: string;
  catalog: string;
  updatedAt: string;
}

export interface WinUtilDeviceState {
  catalog: string;
  server: boolean;
  busy: boolean;
  items: WinUtilItemRow[];
}

export interface WinUtilRunInput {
  action: WinUtilAction;
  items: { key: string; choice?: string }[];
  restorePoint: boolean;
  confirm: { agreed: boolean; typed?: string };
}

/** One package manager on a Windows computer (ADR-0112). ok is true only when it was run and worked. */
export interface ManagerState {
  present: boolean;
  ok: boolean;
  version?: string;
  /** Why it is not ok, in a sentence; absent when it is. */
  reason?: string;
}

export interface PackageManagersState {
  winget: ManagerState;
  choco: ManagerState;
  /** When the check last ran (RFC 3339); absent when it never ran. */
  checkedAt?: string;
}

/** One line of the server's own log (ADR-0124). */
export interface ServerLogLine {
  id: string;
  at: string;
  level: "debug" | "info" | "warn" | "error";
  message: string;
  attrs: Record<string, unknown>;
  requestId?: string;
  method?: string;
  path?: string;
  status?: number;
  durationMs?: number;
}

export interface ServerLogPage {
  items: ServerLogLine[];
  next?: string;
  retentionDays: number;
  maxLines: number;
  /** Lines the server could not store since it started. */
  dropped: { count: number; since?: string };
}
