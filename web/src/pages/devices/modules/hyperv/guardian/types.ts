// The guardian package's reads (ADR-0115 section 8.2; server/internal/winmod/hyperv/guardian/types.go). All public data: a guardian is known
// by its two certificate thumbprints, and a read says whether this host holds each private key, never the key.

export interface Guardian {
  name: string;
  signingThumbprint: string;
  encryptionThumbprint: string;
  signingKeyHere: boolean;
  encryptionKeyHere: boolean;
  notAfter: string | null;
}

export interface Protector {
  readable: boolean;
  length: number;
  sha256: string;
  owner: Guardian | null;
  guardians: Guardian[];
}

/** hyperv.vm_tpm_status */
export interface TpmStatus {
  vmId: string;
  vmName: string;
  generation: number;
  state: string;
  tpm: boolean;
  encryptState: boolean;
  shielded: boolean;
  needsProtector: boolean;
  clientAvailable: boolean;
  protector: Protector;
  hostCanOpen: boolean | null;
  ownerHere: boolean | null;
}

export interface HostGuardian extends Guardian {
  local: boolean;
  exportable: boolean | null;
  importedByEasyRMM: boolean;
}

export interface HgsClient {
  mode: string;
  guarded: boolean;
  attestation: string;
  keyProtectionServerUrl: string;
  attestationServerUrl: string;
}

/** hyperv.host_guardians */
export interface HostGuardians {
  available: boolean;
  guardians: HostGuardian[];
  hgs: HgsClient | null;
  truncated: boolean;
}

/** hyperv.guardian_export_public: what the console shows of it (it never sends it; the server reads and injects it). */
export interface PublicGuardian {
  name: string;
  signingThumbprint: string;
  encryptionThumbprint: string;
  notAfter: string | null;
  length: number;
  sha256: string;
}
