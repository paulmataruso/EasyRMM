import {
  Bell,
  Boxes,
  CalendarClock,
  ClipboardCheck,
  Clock,
  Contact,
  FileText,
  HardDrive,
  Key,
  KeyRound,
  LayoutDashboard,
  LayoutGrid,
  ListPlus,
  Lock,
  Mail,
  MonitorDown,
  MonitorSmartphone,
  Network,
  Package,
  Paperclip,
  ScrollText,
  Settings,
  ShieldCheck,
  ShieldHalf,
  ShieldPlus,
  SlidersHorizontal,
  SquareTerminal,
  Tag,
  UsersRound,
  type LucideIcon,
} from "lucide-react";
import type { Permission } from "../../api/types";

// What the organization, site and group pages have in their column (ADR-0072, ADR-0143), without the components: the
// tree asks here whether the level it goes to has the open tab, and it is loaded before any of those pages. A tab is one
// line in LEVEL_TAB_LIST: its id (the `?tab=` value), label, the permission it needs, the levels it appears at and the
// heading it sits under; its component is the line with the same id in levelTabs.tsx. Order in the array is the order
// on screen, the same at every level. A tab that does not apply is hidden, never greyed.

export type Level = "organization" | "site" | "group";

/** The headings of the column, in order. Overview and Install have none. */
export type LevelTabGroup = "Records" | "People and access" | "Monitoring" | "Security" | "Management";

/** What decides whether a tab shows for the selection. */
export interface LevelContext {
  level: Level;
  /** Whether the viewer holds the permission at this selection's level (`useAuth().canAt` for the page's organization or site). */
  can: (permission: Permission) => boolean;
  /** The patching engine is set up (ADR-0030). */
  patchingConfigured: boolean;
}

export interface LevelTabDef {
  id: string;
  label: string;
  /** Shown before the label in the page's sections, from the set the device page and the main sidebar use. */
  icon: LucideIcon;
  /** The permission checked at the selection's level; null for a tab everyone who can open the page sees. */
  permission: Permission | null;
  levels: readonly Level[];
  group?: LevelTabGroup;
  /** Extra condition beyond the permission. */
  when?: (ctx: LevelContext) => boolean;
}

export const LEVEL_TAB_LIST: readonly LevelTabDef[] = [
  {
    id: "overview",
    label: "Overview",
    icon: LayoutDashboard,
    permission: null,
    levels: ["organization", "site"],
  },
  {
    id: "contacts",
    label: "Contacts",
    icon: Contact,
    permission: "doc.view",
    levels: ["organization"],
    group: "Records",
  },
  {
    // The asset record (ADR-0066, slice 2): hardware with its warranty and age, at every level.
    id: "assets",
    label: "Assets",
    icon: Tag,
    permission: "doc.view",
    levels: ["organization", "site", "group"],
    group: "Records",
  },
  {
    // Pages, with search, for the customer's documentation (ADR-0066, slice 1).
    id: "documentation",
    label: "Documentation",
    icon: FileText,
    permission: "doc.view",
    levels: ["organization", "site"],
    group: "Records",
  },
  {
    // Logins, licence keys and Wi-Fi keys, sealed in the keystore (ADR-0066, slice 7), and the saved accounts that sign in
    // to consoles and remote desktop. A group keeps no keystore credentials; its saved accounts are on its Remote access tab.
    id: "credentials",
    label: "Credentials",
    icon: KeyRound,
    permission: "doc.view",
    levels: ["organization", "site"],
    group: "Records",
  },
  {
    // Contracts, diagrams and photos kept with the customer (ADR-0066, slice 3).
    id: "files",
    label: "Files",
    icon: Paperclip,
    permission: "doc.view",
    levels: ["organization", "site"],
    group: "Records",
  },
  {
    // VLANs, subnets, addresses and internet connections (ADR-0066, slice 5).
    id: "network",
    label: "Network",
    icon: Network,
    permission: "doc.view",
    levels: ["organization", "site"],
    group: "Records",
  },
  {
    // The site's BMC reader and its management controllers, read over Redfish (ADR-0098).
    id: "server-hardware",
    label: "Server hardware",
    icon: HardDrive,
    permission: "site.view",
    levels: ["site"],
    group: "Records",
  },
  {
    // The virtual machines of the Hyper-V hosts and the EasyRMM computer each one is (ADR-0099 section 7).
    id: "virtual-machines",
    label: "Virtual machines",
    icon: Boxes,
    permission: "hyperv.view",
    levels: ["organization", "site"],
    group: "Records",
  },
  {
    // Fields an organization adds to its records, and the shared ones (ADR-0066, slice 6).
    id: "custom-fields",
    label: "Custom fields",
    icon: ListPlus,
    permission: "doc.view",
    levels: ["organization"],
    group: "Records",
  },
  {
    id: "people",
    label: "People",
    icon: UsersRound,
    permission: "user.view",
    levels: ["organization"],
    group: "People and access",
  },
  {
    // At the organization, the switch for the shared remote desktop credentials (ADR-0079, slice 4) with a line pointing
    // to the Credentials tab; at the site, that line. A group keeps no keystore credentials, so its saved accounts live here.
    id: "remote-access",
    label: "Remote access",
    icon: MonitorSmartphone,
    permission: "device.remote_desktop",
    levels: ["organization", "site", "group"],
    group: "People and access",
  },
  {
    // The organization's SSH key library (ADR-0102). Shown to whoever may view devices; the tab says "no access" to
    // those who may not harden.
    id: "ssh-keys",
    label: "SSH keys",
    icon: SquareTerminal,
    permission: "device.view",
    levels: ["organization"],
    group: "People and access",
  },
  {
    id: "alert-policies",
    label: "Alert policies",
    icon: Bell,
    permission: "monitoring.view",
    levels: ["organization", "site"],
    group: "Monitoring",
  },
  {
    // Notification channels, their tests and the delivery log (ADR-0053): an organization's administrators.
    id: "notifications",
    label: "Notifications",
    icon: Mail,
    permission: "notification.manage",
    levels: ["organization"],
    group: "Monitoring",
  },
  {
    // The windows of the sites, during which notifications are held and scheduled tasks may run (ADR-0053).
    id: "maintenance-windows",
    label: "Maintenance windows",
    icon: CalendarClock,
    permission: "monitoring.view",
    levels: ["organization", "site"],
    group: "Monitoring",
  },
  {
    // How long the organization's device logs are kept and its daily limits, and its own syslog destinations (ADR-0060).
    // Seen by the organization's managers and by the platform administrators who set the kept-for values
    // (`settings.manage`, a platform permission): Settings > Log settings points the latter here, so the pointer is
    // never a dead end. Editing the values needs `settings.manage`; everyone else reads what is in effect.
    id: "logs",
    label: "Logs",
    icon: ScrollText,
    permission: null,
    levels: ["organization"],
    group: "Monitoring",
    when: (ctx) => ctx.can("org.manage") || ctx.can("settings.manage"),
  },
  {
    id: "security",
    label: "Security",
    icon: ShieldHalf,
    permission: "defender.view",
    levels: ["organization", "site"],
    group: "Security",
  },
  {
    id: "hardening",
    label: "Hardening",
    icon: ShieldCheck,
    permission: "device.view",
    levels: ["organization", "site", "group"],
    group: "Security",
  },
  {
    // Compliance (ADR-0078): the results, the fix queue and the module's switch. It is shown to those who may view it.
    id: "compliance",
    label: "Compliance",
    icon: ClipboardCheck,
    permission: "compliance.view",
    levels: ["organization"],
    group: "Security",
  },
  {
    // Every encrypted volume with its state, method, escrow and rotation, and its history (ADR-0081, 2026-12-12).
    id: "encryption",
    label: "Encryption",
    icon: Lock,
    permission: "device.view",
    levels: ["organization", "site", "group"],
    group: "Security",
  },
  {
    id: "recovery-keys",
    label: "Recovery keys",
    icon: Key,
    permission: "org.manage",
    levels: ["organization"],
    group: "Security",
  },
  {
    id: "patching",
    label: "Patching",
    icon: ShieldPlus,
    permission: "patch.configure",
    levels: ["organization", "site"],
    group: "Management",
    when: (ctx) => ctx.patchingConfigured,
  },
  {
    // Installs on check-in and the software policies of the level (ADR-0028, ADR-0143).
    id: "software",
    label: "Software",
    icon: Package,
    permission: "software.manage",
    levels: ["organization", "site", "group"],
    group: "Management",
  },
  {
    id: "windows-modules",
    label: "Windows modules",
    icon: LayoutGrid,
    permission: "org.view",
    levels: ["organization", "site"],
    group: "Management",
  },
  {
    // Time (ADR-0086, amendment 1): the NTP and time zone policy, each computer's time against it, and the clock alerts.
    id: "time",
    label: "Time",
    icon: Clock,
    permission: "device.view",
    levels: ["organization", "site", "group"],
    group: "Management",
  },
  {
    // Agent settings (ADR-0058, slice 3): the heartbeat interval and its kin, set here for everything below.
    id: "agent-settings",
    label: "Agent settings",
    icon: SlidersHorizontal,
    permission: "device.view",
    levels: ["organization", "site"],
    group: "Management",
  },
  {
    // The one setting of a device group: group-wide verbose agent logging.
    id: "settings",
    label: "Settings",
    icon: Settings,
    permission: "device.edit",
    levels: ["group"],
    group: "Management",
  },
  {
    id: "install",
    label: "Install",
    icon: MonitorDown,
    permission: "enrollment.manage",
    levels: ["organization", "site"],
  },
];

/** The tabs shown at a level, in order. */
export function visibleTabs<T extends LevelTabDef>(ctx: LevelContext, tabs: readonly T[]): T[] {
  return tabs.filter(
    (t) =>
      t.levels.includes(ctx.level) &&
      (t.permission === null || ctx.can(t.permission)) &&
      (t.when?.(ctx) ?? true),
  );
}

/** Tab ids that were renamed: the old `?tab=` still opens the tab. */
const TAB_ALIASES: Record<string, string> = { "patch-policy": "patching" };

/** The active tab: `?tab=` when it is shown at this level, otherwise Overview. */
export function activeTab<T extends LevelTabDef>(visible: readonly T[], param: string | null): T {
  const wanted = param === null ? null : (TAB_ALIASES[param] ?? param);
  return visible.find((t) => t.id === wanted) ?? visible[0]!;
}

/** The `?tab=` to carry to another level: the open tab when that level shows it to this viewer, otherwise none. */
export function keptTab(ctx: LevelContext, param: string): string | null {
  const id = activeTab(visibleTabs(ctx, LEVEL_TAB_LIST), param)?.id;
  return id === undefined || id === "overview" ? null : id;
}
