// The SSH tab's data (ADR-0102): the shapes of the linux_ssh module's results (server/internal/winmod/linuxssh/types.go),
// the sshd settings the console may change, and what each refusal says to a person.

export interface SshSetting {
  name: string;
  value: string;
  /** The file that sets it; empty for sshd's own default. */
  source?: string;
}
export interface SshMatchBlock {
  criteria: string;
  source?: string;
  settings: SshSetting[];
}
export interface SshHostKey {
  path: string;
  keyType: string;
  bits: number;
  fingerprint: string;
  publicKey: string;
}
export interface SshStatus {
  version: string;
  unit: string;
  active: boolean;
  socketActivated: boolean;
  ports: number[];
  listenAddresses: string[];
  settings: SshSetting[];
  matches: SshMatchBlock[];
  hardeningKeys: string[];
  cryptoPolicy?: string;
  selinux?: string;
  hostKeys: SshHostKey[];
  openChange?: string;
  canRevert: boolean;
}
export interface SshKeyLine {
  id: string;
  keyType?: string;
  bits?: number;
  fingerprint?: string;
  comment?: string;
  options?: string[];
  unparsed?: boolean;
}
export interface SshKeyPair {
  path: string;
  keyType: string;
  bits: number;
  fingerprint: string;
  publicKey: string;
  encrypted?: boolean;
}
export interface SshUser {
  name: string;
  uid: number;
  home: string;
  shell: string;
  admin: boolean;
  locked: boolean;
  expired: boolean;
  sshAllowed: boolean;
  keysFile: string;
  keysFileSupported: boolean;
  keys: SshKeyLine[];
  keyPairs: SshKeyPair[];
}
export interface SshUsers {
  users: SshUser[];
  nextFromUid: number | null;
}
export interface SshSession {
  user: string;
  remote: string;
  local: string;
  port: number;
}
export interface SshSessions {
  sessions: SshSession[];
}
export interface SshGuard {
  code: string;
  ok: boolean;
  message?: string;
}
export interface SshPreview {
  diff: string;
  before: SshSetting[];
  after: SshSetting[];
  guards: SshGuard[];
  allowed: boolean;
  selinuxPort?: number;
  installsPackage?: string;
  warnings?: string[];
}
export interface SshChangeState {
  opId: string;
  state: string;
  reason?: string;
  deadline?: string;
  probed?: number[];
}
export interface SshApplied {
  change: SshChangeState;
  summary: string;
}

/** A key the keystore holds for this computer (a row of ssh_keys), the source of a restore or a show. */
export interface SshBackup {
  id: string;
  kind: "host" | "user";
  keyType: string;
  bits: number;
  fingerprint: string;
  publicKey: string;
  path: string;
  linuxUser?: string;
  deviceId: string | null;
  deviceName: string;
  credentialId: string | null;
  supersededAt: string | null;
  createdAt: string;
}

export const MODULE = "linux_ssh";
export const act = (name: string) => `${MODULE}.${name}`;

export type SettingKind = "enum" | "int" | "text";
export interface SettingDef {
  /** The catalogue parameter. */
  name: string;
  /** The keyword in sshd_config (and, lower-cased, in `sshd -T`). */
  sshd: string;
  label: string;
  kind: SettingKind;
  options?: string[];
  min?: number;
  max?: number;
  help?: string;
}

const YN = ["yes", "no"];
/** The settings the console changes, in the order they show (ADR-0102 section 4.5). */
export const SETTINGS: SettingDef[] = [
  { name: "ports", sshd: "Port", label: "Ports", kind: "text", help: "Comma separated, for example 22,2222." },
  { name: "listenAddress", sshd: "ListenAddress", label: "Listen addresses", kind: "text", help: "Comma separated; blank listens on every address." },
  { name: "addressFamily", sshd: "AddressFamily", label: "Address family", kind: "enum", options: ["any", "inet", "inet6"] },
  { name: "permitRootLogin", sshd: "PermitRootLogin", label: "Root sign-in", kind: "enum", options: ["yes", "no", "prohibit-password", "forced-commands-only"] },
  { name: "pubkeyAuthentication", sshd: "PubkeyAuthentication", label: "Key sign-in", kind: "enum", options: YN },
  { name: "passwordAuthentication", sshd: "PasswordAuthentication", label: "Password sign-in", kind: "enum", options: YN },
  { name: "kbdInteractiveAuthentication", sshd: "KbdInteractiveAuthentication", label: "Keyboard-interactive sign-in", kind: "enum", options: YN },
  { name: "authenticationMethods", sshd: "AuthenticationMethods", label: "Required methods", kind: "text", help: "For example publickey,password. Blank asks for one method." },
  { name: "maxAuthTries", sshd: "MaxAuthTries", label: "Attempts per connection", kind: "int", min: 3, max: 10 },
  { name: "loginGraceTime", sshd: "LoginGraceTime", label: "Time to sign in (seconds)", kind: "int", min: 10, max: 600 },
  { name: "maxSessions", sshd: "MaxSessions", label: "Sessions per connection", kind: "int", min: 1, max: 1000 },
  { name: "maxStartups", sshd: "MaxStartups", label: "Unauthenticated connections", kind: "text", help: "A number, or start:rate:full such as 10:30:60." },
  { name: "clientAliveInterval", sshd: "ClientAliveInterval", label: "Keep-alive interval (seconds)", kind: "int", min: 0, max: 3600 },
  { name: "clientAliveCountMax", sshd: "ClientAliveCountMax", label: "Missed keep-alives allowed", kind: "int", min: 0, max: 100 },
  { name: "x11Forwarding", sshd: "X11Forwarding", label: "X11 forwarding", kind: "enum", options: YN },
  { name: "allowAgentForwarding", sshd: "AllowAgentForwarding", label: "Agent forwarding", kind: "enum", options: YN },
  { name: "allowTcpForwarding", sshd: "AllowTcpForwarding", label: "TCP forwarding", kind: "enum", options: ["yes", "no", "local", "remote"] },
  { name: "permitTunnel", sshd: "PermitTunnel", label: "Tunnel devices", kind: "enum", options: ["yes", "no", "point-to-point", "ethernet"] },
  { name: "gatewayPorts", sshd: "GatewayPorts", label: "Gateway ports", kind: "enum", options: ["yes", "no", "clientspecified"] },
  { name: "allowUsers", sshd: "AllowUsers", label: "Allowed accounts", kind: "text", help: "Space separated. Blank allows every account." },
  { name: "denyUsers", sshd: "DenyUsers", label: "Denied accounts", kind: "text", help: "Space separated." },
  { name: "allowGroups", sshd: "AllowGroups", label: "Allowed groups", kind: "text", help: "Space separated. Blank allows every group." },
  { name: "denyGroups", sshd: "DenyGroups", label: "Denied groups", kind: "text", help: "Space separated." },
  { name: "useDNS", sshd: "UseDNS", label: "Look up client names", kind: "enum", options: YN },
  { name: "printMotd", sshd: "PrintMotd", label: "Show the message of the day", kind: "enum", options: YN },
  { name: "logLevel", sshd: "LogLevel", label: "Log level", kind: "enum", options: ["QUIET", "FATAL", "ERROR", "INFO", "VERBOSE", "DEBUG"] },
];

/** Settings sshd reports but the console never changes. */
export const READ_ONLY = ["Ciphers", "KexAlgorithms", "MACs", "HostKey", "Subsystem", "PermitEmptyPasswords"];

/** Why a settings change was refused, by the guard's code (ADR-0102 section 4.5). */
export const GUARD_TITLES: Record<string, string> = {
  no_way_in: "No administrator could sign in after this",
  would_cut_session: "This would cut a session that is open now",
  port_not_allowed: "The firewall does not allow the new port",
  address_not_here: "The computer has no such address",
  managed_by_hardening: "Hardening manages this setting",
  overridden: "Another file overrides this setting",
  sshd_invalid: "sshd does not accept this configuration",
  selinux_port: "SELinux would block the new port",
};

/** What the module's refusals say, by code. An action's own message is used for a code not listed. */
export const SSH_FAILURES: Record<string, string> = {
  unsafe_permissions: "The account's home or .ssh folder can be written by others, so the keys file was not touched.",
  hard_linked: "The keys file has more than one hard link, so it was not touched.",
  changed_meanwhile: "The keys file changed while this ran. Read it again, then try again.",
  keys_file_unsupported: "This account's keys live where EasyRMM does not write.",
  last_admin_key: "This is the last key that lets an administrator in. Add another way in first.",
  key_exists: "That account already has a key pair there.",
  keystore_unavailable: "The keystore cannot seal a key now. Open the keystore page to see why.",
  revert_pending: "Another change on this computer is waiting to be kept or put back.",
  revert_unavailable: "This computer cannot put a change back by itself, so no change was made.",
  probe_failed: "sshd did not answer after the change, so it was put back.",
};

export function fingerprintShort(fp: string): string {
  return fp.length > 24 ? `${fp.slice(0, 18)}…${fp.slice(-6)}` : fp;
}

export function keyTitle(k: { keyType?: string; bits?: number }): string {
  const t = (k.keyType ?? "").toUpperCase();
  return k.bits ? `${t} ${k.bits}` : t;
}
