// The Hyper-V module's results, as the server's decoders keep them (ADR-0099, section 10). Every state is the name of
// an enum in snake case ("running_critical"), never the words a cmdlet prints.

export interface VmRow {
  id: string;
  name: string;
  state: string;
  generation: number;
  version: string;
  cpuCount: number;
  cpuUsage: number;
  memoryAssigned: number;
  memoryDemand: number;
  memoryStartup: number;
  dynamicMemory: boolean;
  uptimeSeconds: number;
  heartbeat: string;
  replicationHealth: string;
  clustered: boolean;
  incomplete: boolean;
  busy: boolean;
  biosSerial: string;
  macs: string[];
}

export interface VmPage {
  items: VmRow[];
  next: string | null;
  total: number;
}

export interface HvStatus {
  serviceState: string;
  tools: "present" | "missing";
  toolsFeature: string;
  supported: boolean;
  osBuild: number;
  hypervisorPresent: boolean;
  serverCore: boolean;
  cluster: { node: boolean; name: string };
  host: {
    logicalProcessors: number;
    memoryBytes: number;
    memoryFreeBytes: number;
    vmPath: string;
    vhdPath: string;
    numaSpanning: boolean;
    enhancedSession: boolean;
    defaultVersion: string;
    migration: { enabled: boolean; authentication: string; performance: string; maxMigrations: number; maxStorageMigrations: number; networks: string[] };
  } | null;
  replicaServer: { enabled: boolean; allowAnyServer: boolean; kerberosPort: number; certificatePort: number } | null;
  /** null while the service does not run: the number of VMs is unknown, not zero. */
  counts: Record<string, number> | null;
  volumes: { path: string; freeBytes: number; sizeBytes: number }[];
}

export interface HvInventory {
  total: number;
  truncated: boolean;
  vms: { id: string; name: string; state: string; clustered: boolean; serial: string; guid: string; macs: string[] }[];
}

export interface HvJob {
  id: string;
  type: string;
  typeCode: number;
  vmId: string;
  vmName: string;
  percent: number;
  state: string;
  started: string | null;
  errorCode: number;
  message: string;
}

export interface VmDetail extends VmRow {
  notes: string;
  path: string;
  checkpointPath: string;
  smartPagingPath: string;
  autoStartAction: string;
  autoStartDelay: number;
  autoStopAction: string;
  checkpointType: string;
  processor: { count: number; reserve: number; maximum: number; weight: number; compatibility: boolean; exposeVirtualization: boolean } | null;
  memory: { dynamic: boolean; startup: number; minimum: number; maximum: number; buffer: number; priority: number } | null;
  firmware: { secureBoot: boolean; template: string; bootOrder: string[] } | null;
  security: { tpm: boolean; shielded: boolean };
  disks: {
    controller: string;
    number: number;
    location: number;
    path: string;
    vhd: { format: string; type: string; sizeBytes: number; fileSizeBytes: number; minimumSizeBytes: number | null; parentPath: string } | null;
  }[];
  dvds: { number: number; location: number; path: string }[];
  adapters: {
    id: string;
    name: string;
    switchId: string;
    switchName: string;
    connected: boolean;
    mac: string;
    dynamicMac: boolean;
    vlanMode: string;
    vlanId: number;
    ips: string[];
  }[];
  integrationServices: { id: string; name: string; enabled: boolean; status: string }[];
  metering: boolean;
  replication: { state: string; mode: string; health: string };
  checkpointCount: number;
  parentCheckpointId: string;
  shielded: boolean;
  job: HvJob | null;
}

export interface HvBrowse {
  path: string;
  parent: string;
  volumes: { path: string; label: string; freeBytes: number; sizeBytes: number }[];
  defaults: { label: string; path: string }[];
  items: { name: string; path: string; kind: "folder" | "file"; sizeBytes: number; modified: string | null }[];
  truncated: boolean;
}
