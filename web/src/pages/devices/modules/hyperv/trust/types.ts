/** What hyperv.host_trust_status answers (server/internal/winmod/hyperv/trust/trust.go). */
export interface TrustGrant {
  grantId: string;
  peerDeviceId: string;
  peerName: string;
  peerSid: string;
  createdAt: string;
  expiresAt: string;
  added: boolean;
  deferred: boolean;
  overdue: boolean;
  armed: boolean;
  lastError: string | null;
}

export interface TrustEnded {
  grantId: string;
  peerDeviceId: string;
  peerName: string;
  peerSid: string;
  endedAt: string;
  how: string;
  removed: boolean;
}

export interface TrustStatus {
  domainMember: boolean;
  domainController: boolean;
  domain: string;
  computerName: string;
  computerSid: string;
  members: { sid: string; name: string }[];
  grants: TrustGrant[];
  ended: TrustEnded[];
  smbInbound: boolean | null;
  listenerRule: boolean | null;
  smbEncryption: boolean | null;
}
