// Picks a key of the organization's SSH key library (ADR-0102). Used where a public key is added to a computer: the SSH
// tab's "Add a key" and, later, the library's own deploy. It reads the library, which needs device.harden at the organization.

import { useApi } from "../../api/hooks";
import { SelectField } from "../ui";

export interface LibraryKey {
  id: string;
  name: string;
  keyType: string;
  bits: number;
  fingerprint: string;
  publicKey: string;
  comment: string;
}

/** The line a library key is added to an authorized_keys file as. */
export function authorizedLine(k: LibraryKey): string {
  return k.comment ? `${k.publicKey} ${k.comment}` : k.publicKey;
}

export function KeyPicker({ organizationId, value, onChange, label = "Key from the library" }: {
  organizationId: string;
  value: string;
  /** The chosen key, or null when the choice is cleared. */
  onChange: (key: LibraryKey | null) => void;
  label?: string;
}) {
  const keys = useApi<{ keys: LibraryKey[] }>(`/organizations/${organizationId}/ssh-keys`, undefined, { staleTime: 30_000 });
  const list = keys.data?.keys ?? [];
  return (
    <SelectField
      label={label}
      value={value}
      disabled={keys.isPending || list.length === 0}
      hint={keys.isError ? "The library could not be read. Paste the key instead." : list.length === 0 && !keys.isPending ? "The library has no keys yet. Paste one instead." : undefined}
      onChange={(e) => onChange(list.find((k) => k.id === e.target.value) ?? null)}
    >
      <option value="">Paste a key instead</option>
      {list.map((k) => (
        <option key={k.id} value={k.id}>
          {k.name} ({k.keyType.toUpperCase()}
          {k.bits ? ` ${k.bits}` : ""})
        </option>
      ))}
    </SelectField>
  );
}
