import { useEffect, useState, type FormEvent } from "react";
import { KeyRound, Trash2 } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { RdpCredential, RdpCredentialInput } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Badge, Button, InlineError, TextField } from "../../components/ui";

/** How a remote RDP session signs in: with a credential saved for the device, or with what is typed in the session. */
export type RdpChoice = { mode: "saved"; id: string } | { mode: "typed" };

export const rdpCredentialsPath = (deviceId: string) => `/devices/${deviceId}/rdp-credentials`;

export function accountOf(c: Pick<RdpCredential, "domain" | "username">): string {
  return c.domain ? `${c.domain}\\${c.username}` : c.username;
}

/**
 * Shown before an RDP session opens for a person who has a credential saved for the device (ADR-0079): sign in with
 * it, or type credentials in the session as before. The password is on the server; this page never has it. A person's
 * own credential comes first and is chosen by default: where both exist, it wins over the shared one.
 */
export function RdpChooser({ credentials, deviceName, onChoose, onManage }: {
  credentials: RdpCredential[];
  deviceName: string;
  onChoose: (choice: RdpChoice) => void;
  onManage: () => void;
}) {
  const [picked, setPicked] = useState(credentials[0]?.id ?? "");
  return (
    <div className="flex h-full items-center justify-center p-4">
      <form
        aria-label="How to sign in"
        className="flex w-full max-w-md flex-col gap-3 rounded-lg border border-line bg-surface p-4"
        onSubmit={(e) => {
          e.preventDefault();
          onChoose(picked ? { mode: "saved", id: picked } : { mode: "typed" });
        }}
      >
        <h2 className="text-sm font-medium text-fg">Sign in to {deviceName}</h2>
        <RdpChoiceList credentials={credentials} picked={picked} onPick={setPicked} typedLabel="Type credentials in the session" />
        <div className="flex items-center justify-between gap-2 pt-1">
          <Button type="button" variant="ghost" size="sm" icon={<KeyRound className="size-3.5" aria-hidden />} onClick={onManage}>
            Manage saved credentials
          </Button>
          <Button type="submit" variant="primary">
            Connect
          </Button>
        </div>
      </form>
    </div>
  );
}

/**
 * The choice itself: each saved credential, then typing one. The Hyper-V console and remote desktop dialogs use it too
 * (ADR-0104), so a person chooses an account the same way everywhere. `picked` is a credential's id, or "" for typing.
 */
export function RdpChoiceList({ credentials, picked, onPick, typedLabel, name = "rdp-credential" }: {
  credentials: RdpCredential[];
  picked: string;
  onPick: (id: string) => void;
  typedLabel: string;
  name?: string;
}) {
  return (
    <>
      <fieldset className="flex flex-col gap-2">
        <legend className="sr-only">Credentials</legend>
        {credentials.map((c) => (
          <label key={c.id} className="flex cursor-pointer items-start gap-2 rounded-md border border-line p-2 text-sm has-[:checked]:border-accent/60 has-[:checked]:bg-accent-soft">
            <input type="radio" name={name} className="mt-0.5" checked={picked === c.id} onChange={() => onPick(c.id)} />
            <span className="min-w-0">
              <span className="block truncate font-medium text-fg">
                {c.scope === "device" ? `Use the shared credential “${c.label}”` : `Use the saved credential “${c.label}”`}
              </span>
              <span className="block truncate font-mono text-xs text-muted">{accountOf(c)}</span>
              {c.scope === "device" && <span className="block text-xs text-muted">Shared by your organization</span>}
            </span>
          </label>
        ))}
        <label className="flex cursor-pointer items-start gap-2 rounded-md border border-line p-2 text-sm has-[:checked]:border-accent/60 has-[:checked]:bg-accent-soft">
          <input type="radio" name={name} className="mt-0.5" checked={picked === ""} onChange={() => onPick("")} />
          <span className="font-medium text-fg">{typedLabel}</span>
        </label>
      </fieldset>
      {picked && <p className="text-xs text-muted">A saved credential asks you to confirm with your second factor first. It is never shown to you or to the browser.</p>}
    </>
  );
}

/**
 * Saves, replaces and deletes the person's own credential for a device, and, for a person who manages it, the
 * computer's shared one (shown under its own heading). Asks for step-up through the API client.
 */
export function RdpCredentialsDialog({ open, onClose, deviceId, deviceName, credentials, canManageShared = false, onChanged, onUse }: {
  open: boolean;
  onClose: () => void;
  deviceId: string;
  deviceName: string;
  credentials: RdpCredential[];
  /** The person may save, replace and delete the shared credential (the organization has it on). */
  canManageShared?: boolean;
  /** Called after any change, to read the list again. */
  onChanged: () => void;
  /** Called with a credential that was just saved, so a session can start with it. */
  onUse: (id: string) => void;
}) {
  const personal = credentials.find((c) => c.scope === "user");
  const shared = credentials.find((c) => c.scope === "device");
  return (
    <Dialog
      open={open}
      onClose={onClose}
      title="Saved RDP credential"
      description={`Saved for ${deviceName}. The password is stored encrypted on the server and cannot be read back; use it by choosing it when you connect.`}
    >
      <div className="flex flex-col gap-5">
        <CredentialEditor open={open} deviceId={deviceId} scope="user" current={personal} onChanged={onChanged} onUse={onUse} onClose={onClose} />
        {canManageShared ? (
          <section aria-label="Shared credential" className="flex flex-col gap-3 border-t border-line pt-4">
            <div className="flex items-center gap-2">
              <h3 className="text-sm font-medium text-fg">Shared by your organization</h3>
              {shared?.unused && <Badge tone="warn">not used for 180 days</Badge>}
            </div>
            <p className="text-sm text-muted">
              One credential for this computer that every technician here can sign in with, without seeing it. Each use is recorded.
            </p>
            <CredentialEditor open={open} deviceId={deviceId} scope="device" current={shared} onChanged={onChanged} onClose={onClose} />
          </section>
        ) : (
          shared && (
            <section aria-label="Shared credential" className="flex flex-col gap-1 border-t border-line pt-4 text-sm">
              <h3 className="font-medium text-fg">Shared by your organization</h3>
              <span className="truncate font-mono text-xs text-muted">{accountOf(shared)}</span>
              <p className="text-muted">You can sign in with it by choosing it when you connect. Only an administrator changes it.</p>
            </section>
          )
        )}
      </div>
    </Dialog>
  );
}

/** One credential's form: its current account with Delete, and a form that saves or replaces it. */
function CredentialEditor({ open, deviceId, scope, current, onChanged, onUse, onClose }: {
  open: boolean;
  deviceId: string;
  scope: "user" | "device";
  current: RdpCredential | undefined;
  onChanged: () => void;
  /** Personal credentials only: a session starts with the one just saved. */
  onUse?: (id: string) => void;
  onClose: () => void;
}) {
  const toast = useToast();
  const isShared = scope === "device";
  const [form, setForm] = useState<RdpCredentialInput>({ label: "", domain: "", username: "", password: "" });
  useEffect(() => {
    if (!open) return;
    setForm({ label: current?.label ?? "", domain: current?.domain ?? "", username: current?.username ?? "", password: "" });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, current?.id]);

  const save = useApiMutation((req: RdpCredentialInput) => api.put<RdpCredential>(rdpCredentialsPath(deviceId), req), {
    onSuccess: (saved) => {
      // The password leaves the form as soon as it is sent.
      setForm((f) => ({ ...f, password: "" }));
      toast.success(isShared ? "Shared credential saved." : current ? "Saved credential replaced." : "Credential saved for this device.");
      onChanged();
      onUse?.(saved.id);
    },
  });
  const remove = useApiMutation((id: string) => api.del(`${rdpCredentialsPath(deviceId)}/${id}`), {
    onSuccess: () => {
      toast.success(isShared ? "Shared credential deleted." : "Saved credential deleted.");
      onChanged();
    },
  });
  useEffect(() => {
    if (open) {
      save.reset();
      remove.reset();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  const set = <K extends keyof RdpCredentialInput>(k: K, v: RdpCredentialInput[K]) => setForm((f) => ({ ...f, [k]: v }));

  function submit(e: FormEvent) {
    e.preventDefault();
    const req = { label: form.label.trim(), domain: form.domain.trim(), username: form.username.trim(), password: form.password };
    save.mutate(isShared ? { ...req, scope: "device" } : req);
  }

  const saveLabel = isShared ? (current ? "Replace the shared credential" : "Save the shared credential") : current ? "Replace and connect" : "Save and connect";
  return (
    <div className="flex flex-col gap-3.5">
      {current && (
        <div className="flex items-center justify-between gap-2 rounded-md border border-line p-2 text-sm">
          <span className="min-w-0">
            <span className="block truncate font-medium text-fg">{current.label}</span>
            <span className="block truncate font-mono text-xs text-muted">{accountOf(current)}</span>
          </span>
          <Button
            size="sm"
            variant="danger"
            icon={<Trash2 className="size-3.5" aria-hidden />}
            loading={remove.isPending}
            onClick={() => remove.mutate(current.id)}
            aria-label={isShared ? "Delete the shared credential" : undefined}
          >
            Delete
          </Button>
        </div>
      )}
      <form onSubmit={submit} className="flex flex-col gap-3.5" autoComplete="off">
        <p className="text-sm font-medium text-fg">
          {current ? "Replace the credential" : isShared ? "Save a shared credential for this device" : "Save a credential for this device"}
        </p>
        <TextField label="Label" value={form.label} onChange={(e) => set("label", e.target.value)} error={fieldError(save.error, "label")} maxLength={100} hint="Optional. The user name is used when empty." />
        <TextField label="Domain" value={form.domain} onChange={(e) => set("domain", e.target.value)} error={fieldError(save.error, "domain")} maxLength={255} hint="Leave empty for a local account." />
        <TextField label="User name" value={form.username} onChange={(e) => set("username", e.target.value)} error={fieldError(save.error, "username")} required maxLength={255} />
        <TextField
          label={current ? "New password" : "Password"}
          type="password"
          autoComplete="new-password"
          value={form.password}
          onChange={(e) => set("password", e.target.value)}
          error={fieldError(save.error, "password")}
          required
          maxLength={1024}
        />
        <InlineError error={save.error ?? remove.error} fields={["label", "domain", "username", "password"]} />
        <Alert tone="info">Saving asks you to confirm with your authenticator app or security key.</Alert>
        <div className="flex justify-end gap-2 pt-1">
          {!isShared && (
            <Button type="button" onClick={onClose}>
              Close
            </Button>
          )}
          <Button type="submit" variant="primary" loading={save.isPending} disabled={!form.username.trim() || !form.password}>
            {saveLabel}
          </Button>
        </div>
      </form>
    </div>
  );
}
