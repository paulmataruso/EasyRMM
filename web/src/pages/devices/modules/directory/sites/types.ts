// The shapes of ADR-0132's results, as the server's activedirectory package decodes them.

export interface SiteServer {
  name: string;
  dnsName: string;
  bridgehead: boolean;
}

export interface AdSite {
  name: string;
  description: string;
  location: string;
  topologyGenerator: string;
  servers: SiteServer[];
}

export interface AdSubnet {
  name: string;
  site: string;
  location: string;
  description: string;
}

export interface AdSiteLink {
  name: string;
  transport: string;
  sites: string[];
  cost: number | null;
  intervalMinutes: number | null;
  scheduled: boolean;
}

export interface AdSites {
  sites: AdSite[];
  subnets: AdSubnet[];
  links: AdSiteLink[];
  truncated: boolean;
}
