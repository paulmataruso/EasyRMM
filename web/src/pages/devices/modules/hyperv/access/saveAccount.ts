import { api } from "../../../../../api/client";
import type { RdpCredential, RdpCredentialInput } from "../../../../../api/types";
import { rdpCredentialsPath } from "../../../RdpCredentials";
import { credentialOf, type AccountValue } from "./AccountChooser";

/**
 * The credential part of an open request, saving the typed account first when the person ticked "save". The save is the same
 * call a device's remote desktop makes (PUT /devices/:id/rdp-credentials), on the computer the credential belongs to: the
 * Hyper-V host for a console, the linked computer for a guest session. A console's account is then marked for VM consoles. The
 * session opens with the saved credential's id, so the password goes to the server once and is not sent again.
 */
export async function credentialForOpen(v: AccountValue, deviceId: string | null, forConsole: boolean) {
  if (v.picked || !v.save || !deviceId) return credentialOf(v);
  const input: RdpCredentialInput = { label: "", domain: v.domain.trim(), username: v.username.trim(), password: v.password };
  const saved = await api.put<RdpCredential>(rdpCredentialsPath(deviceId), input);
  if (forConsole) await api.put(`${rdpCredentialsPath(deviceId)}/${saved.id}/vm-console`, { allowed: true });
  return { savedId: saved.id };
}
