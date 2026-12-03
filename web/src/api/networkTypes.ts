// Network documentation (ADR-0066, slice 5).

export interface Vlan {
  id: string;
  organizationId: string;
  siteId: string;
  siteName: string;
  number: number;
  name: string;
  notes: string;
  canManage: boolean;
}

export type Addressing = "static" | "dhcp";

export interface Subnet {
  id: string;
  organizationId: string;
  siteId: string;
  siteName: string;
  cidr: string;
  name: string;
  vlanId: string | null;
  vlanNumber: number | null;
  vlanName?: string;
  gateway: string | null;
  dnsServers: string[];
  addressing: Addressing;
  dhcpRangeStart: string | null;
  dhcpRangeEnd: string | null;
  dhcpServerAssetId: string | null;
  dhcpServerAssetName?: string;
  dhcpServerNote: string;
  notes: string;
  assigned: number;
  canManage: boolean;
}

export interface SubnetInput {
  siteId: string;
  cidr: string;
  name: string;
  vlanId: string | null;
  gateway: string | null;
  dnsServers: string[];
  addressing: Addressing;
  dhcpRangeStart: string | null;
  dhcpRangeEnd: string | null;
  dhcpServerAssetId: string | null;
  dhcpServerNote: string;
  notes: string;
}

export interface IpAssignment {
  id: string;
  organizationId: string;
  siteId: string;
  subnetId: string;
  subnetCidr: string;
  address: string;
  kind: "static" | "reserved";
  assetId: string | null;
  assetName?: string;
  description: string;
  notes: string;
  canManage: boolean;
}

export interface SubnetDevice {
  deviceId: string;
  name: string;
  siteId: string;
  siteName: string;
  interface: string;
  mac: string;
  addresses: string[];
  gateways: string[];
  dnsServers: string[];
  reportedAt: string;
}

export interface InternetConnection {
  assetId: string;
  assetName: string;
  siteId: string;
  siteName: string;
  provider: string;
  circuitId: string;
  accountNumber: string;
  bandwidthDownKbps: number | null;
  bandwidthUpKbps: number | null;
  staticAddresses: string[];
  contractEnd: string | null;
  canManage: boolean;
}
