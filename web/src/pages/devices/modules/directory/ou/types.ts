// The shapes of the organizational unit results (ADR-0128), as the server's activedirectory package decodes them.

export interface OuDetail {
  dn: string;
  name: string;
  parent: string;
  description: string;
  protectedFromDelete: boolean;
  writable: boolean;
  reason: string;
  children: { users: number; computers: number; groups: number; units: number; other: number };
  inside: number;
  blocksInheritance: boolean;
  gpos: { id: string; name: string; enabled: boolean; enforced: boolean }[];
}

export interface OuPlaced {
  dn: string;
}
