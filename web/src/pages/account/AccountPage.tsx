import { useState, type FormEvent } from "react";
import { useNavigate } from "react-router";
import { Check, Copy, KeyRound, LogIn, LogOut, Plus, ShieldCheck, Trash2 } from "lucide-react";
import { useQueryClient } from "@tanstack/react-query";
import { api, ApiError, errorMessage, fieldError } from "../../api/client";
import { pathKey, useApi, useApiMutation, useList } from "../../api/hooks";
import type { AuthOptions, LinkedIdentity, RecoveryCodes, SecurityKey, SessionItem, SessionView, SsoButton } from "../../api/types";
import { useAuth } from "../../auth/AuthContext";
import { keyAvailability, oldNameKey } from "../../auth/webauthn";
import { ConfirmDialog, Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, Card, ErrorState, InlineError, KeyValueList, PageHeader, Spinner, TableWrap, TextField } from "../../components/ui";
import { describeUserAgent, formatDateTime, formatRelative } from "../../lib/format";
import { MfaEnrollment, PASSWORD_HINT, passwordProblem, RecoveryCodesView, SecurityKeyEnrollment } from "../auth/AuthPages";

export function AccountPage() {
  const { session } = useAuth();
  if (!session) return null;
  return (
    <>
      <PageHeader title="Account" subtitle="Your profile, password, second factors and signed-in sessions." />
      <div className="grid grid-cols-1 items-start gap-5 xl:grid-cols-2">
        <ProfileCard />
        <PasswordCard />
        <SecondFactorCard />
        <SecurityKeysCard />
        <SingleSignOnCard />
        <APIKeysCard />
        <SessionsCard />
      </div>
    </>
  );
}

function ProfileCard() {
  const { session, refresh } = useAuth();
  const toast = useToast();
  const [name, setName] = useState(session?.user.displayName ?? "");
  const save = useApiMutation((displayName: string) => api.patch("/me", { displayName }), {
    invalidate: ["/users", "/audit"],
    onSuccess: async () => {
      await refresh();
      toast.success("Name updated.");
    },
  });
  if (!session) return null;
  return (
    <Card title="Profile">
      <form
        onSubmit={(e) => {
          e.preventDefault();
          save.mutate(name.trim());
        }}
        className="flex flex-col gap-3.5"
      >
        <KeyValueList items={[["Email", session.user.email]]} />
        <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} error={fieldError(save.error, "displayName")} autoComplete="name" required maxLength={200} />
        <InlineError error={save.error} fields={["displayName"]} />
        <div className="flex justify-end">
          <Button type="submit" variant="primary" loading={save.isPending} disabled={!name.trim() || name.trim() === session.user.displayName}>
            Save name
          </Button>
        </div>
      </form>
    </Card>
  );
}

function PasswordCard() {
  const toast = useToast();
  const { applySession } = useAuth();
  const [current, setCurrent] = useState("");
  const [next, setNext] = useState("");
  const [confirm, setConfirm] = useState("");
  const local = next ? passwordProblem(next, confirm) : null;
  // The session continues under a new token, so the server returns it (with a new CSRF token).
  const save = useApiMutation((body: { currentPassword: string; newPassword: string }) => api.post<SessionView>("/auth/password", body), {
    invalidate: ["/auth/sessions", "/audit"],
    onSuccess: (view) => {
      applySession(view);
      setCurrent("");
      setNext("");
      setConfirm("");
      toast.success("Password changed. Your other sessions were signed out.");
    },
  });

  function submit(e: FormEvent) {
    e.preventDefault();
    if (local || next !== confirm) return;
    save.mutate({ currentPassword: current, newPassword: next });
  }

  return (
    <Card title="Password">
      <form onSubmit={submit} className="flex flex-col gap-3.5">
        <TextField
          label="Current password"
          type="password"
          autoComplete="current-password"
          value={current}
          onChange={(e) => setCurrent(e.target.value)}
          error={fieldError(save.error, "currentPassword")}
          required
        />
        <TextField
          label="New password"
          type="password"
          autoComplete="new-password"
          value={next}
          onChange={(e) => setNext(e.target.value)}
          error={fieldError(save.error, "newPassword")}
          hint={PASSWORD_HINT}
          required
        />
        <TextField
          label="Confirm new password"
          type="password"
          autoComplete="new-password"
          value={confirm}
          onChange={(e) => setConfirm(e.target.value)}
          error={confirm && next !== confirm ? "The passwords do not match." : null}
          required
        />
        <InlineError error={save.error} fields={["currentPassword", "newPassword"]} />
        <div className="flex justify-end">
          <Button type="submit" variant="primary" loading={save.isPending} disabled={!current || !!local || next !== confirm}>
            Change password
          </Button>
        </div>
      </form>
    </Card>
  );
}

function SecondFactorCard() {
  const { session, applySession } = useAuth();
  const [codesOpen, setCodesOpen] = useState(false);
  const [enrollOpen, setEnrollOpen] = useState(false);
  const toast = useToast();
  if (!session) return null;
  const { totp, mfaEnabled } = session.user;

  // Step-up ahead of what needs it (ADR-0055): the API client asks for the second factor and sends this again.
  async function confirm() {
    try {
      await api.post("/auth/step-up/check");
      toast.success("Confirmed. Actions that need a second factor are allowed for the next 5 minutes.");
    } catch (err) {
      if (!(err instanceof ApiError && err.code === "step_up_required")) toast.error(errorMessage(err));
    }
  }
  return (
    <Card title="Two-factor authentication">
      <div className="flex flex-col gap-3.5">
        <div className="flex items-start gap-2.5">
          <ShieldCheck
            className={totp ? "mt-0.5 size-5 shrink-0 text-ok" : mfaEnabled ? "mt-0.5 size-5 shrink-0 text-muted" : "mt-0.5 size-5 shrink-0 text-warn"}
            aria-hidden
          />
          <div className="text-sm">
            <p className="font-medium">{totp ? "Authenticator app is on" : "No authenticator app"}</p>
            <p className="text-muted">
              {totp
                ? "You can enter a code from your authenticator app when you sign in. To move to a new phone, ask another administrator to reset your second factor, then set it up again at sign-in."
                : mfaEnabled
                  ? "Optional. An app gives you another way in if you lose your security keys."
                  : "Add an authenticator app or a security key so a stolen password is not enough to sign in."}
            </p>
          </div>
        </div>
        {mfaEnabled && <p className="text-sm text-muted">Recovery codes sign you in once each if you lose every other second factor.</p>}
        <div className="flex flex-wrap gap-2">
          {!totp && (
            <Button variant={mfaEnabled ? "secondary" : "primary"} icon={<ShieldCheck className="size-4" aria-hidden />} onClick={() => setEnrollOpen(true)}>
              Set up authenticator
            </Button>
          )}
          {mfaEnabled && (
            <Button icon={<KeyRound className="size-4" aria-hidden />} onClick={() => setCodesOpen(true)}>
              New recovery codes
            </Button>
          )}
          <Button icon={<ShieldCheck className="size-4" aria-hidden />} onClick={() => void confirm()}>
            Confirm it is you
          </Button>
        </div>
      </div>
      <RecoveryCodesDialog open={codesOpen} onClose={() => setCodesOpen(false)} />
      <Dialog open={enrollOpen} onClose={() => setEnrollOpen(false)} title="Set up authenticator" dismissible={false}>
        {enrollOpen && (
          <MfaEnrollment
            needsPassword
            onConfirmed={(view) => applySession(view)}
            onDone={() => setEnrollOpen(false)}
            onCancel={() => setEnrollOpen(false)}
          />
        )}
      </Dialog>
    </Card>
  );
}

const MAX_KEYS = 10;

function SecurityKeysCard() {
  const { session, applySession, refresh } = useAuth();
  const client = useQueryClient();
  const options = useApi<AuthOptions>("/auth/options", undefined, { staleTime: 300_000 });
  const keys = useList<SecurityKey>("/auth/security-keys");
  const [adding, setAdding] = useState(false);
  const [codesShown, setCodesShown] = useState(false);
  const [removing, setRemoving] = useState<SecurityKey | null>(null);
  if (!session) return null;
  const availability = keyAvailability(options.data?.webauthn);
  const full = keys.items.length >= MAX_KEYS;

  async function added() {
    await client.invalidateQueries({ queryKey: pathKey("/auth/security-keys") });
    await client.invalidateQueries({ queryKey: pathKey("/audit") });
  }

  return (
    <Card title="Security keys and passkeys">
      <div className="flex flex-col gap-3.5">
        <p className="text-sm text-muted">
          Sign in with a key such as a YubiKey, or a passkey on this device or in your password manager. They only work at EasyRMM's own address, so a
          look-alike site cannot use them.
        </p>
        {keys.isPending ? (
          <Spinner />
        ) : keys.isError ? (
          <ErrorState error={keys.error} onRetry={() => void keys.refetch()} compact />
        ) : keys.items.length > 0 ? (
          <ul className="divide-y divide-line rounded-md border border-line">
            {keys.items.map((k) => (
              <li key={k.id} className="flex items-center gap-3 px-3 py-2.5">
                <KeyRound className="size-4 shrink-0 text-muted" aria-hidden />
                <div className="min-w-0 flex-1 text-sm">
                  <p className="flex flex-wrap items-center gap-2 font-medium">
                    <span className="truncate">{k.name}</span>
                    {oldNameKey(k, options.data?.webauthn?.origin) && (
                      <Badge tone="warn" title="This key was made for the console's old name. It still works, but add a key at the new name too, in case the old one stops.">
                        From {k.rpId}
                      </Badge>
                    )}
                    {k.synced && (
                      <Badge tone="neutral" title="A passkey your platform or password manager copies between your devices.">
                        Synced
                      </Badge>
                    )}
                  </p>
                  <p className="text-xs text-muted">
                    Added {formatDateTime(k.createdAt)} ·{" "}
                    {k.lastUsedAt ? <span title={formatDateTime(k.lastUsedAt)}>last used {formatRelative(k.lastUsedAt)}</span> : "not used yet"}
                  </p>
                </div>
                <Button
                  size="sm"
                  variant="danger-ghost"
                  icon={<Trash2 className="size-3.5" aria-hidden />}
                  onClick={() => setRemoving(k)}
                  aria-label={`Remove ${k.name}`}
                >
                  Remove
                </Button>
              </li>
            ))}
          </ul>
        ) : (
          <p className="text-sm">No security keys or passkeys yet.</p>
        )}
        {!availability.usable ? (
          <p className="text-sm text-muted">
            {availability.message}
            {availability.why === "address" && (
              <>
                {" "}
                <a href={`${availability.origin}/account`} className="text-accent hover:underline">
                  Open your account there
                </a>{" "}
                to add one.
              </>
            )}
          </p>
        ) : (
          <div className="flex flex-wrap items-center gap-3">
            <Button
              variant={session.user.mfaEnabled ? "secondary" : "primary"}
              icon={<Plus className="size-4" aria-hidden />}
              onClick={() => setAdding(true)}
              disabled={full || keys.isPending}
            >
              Add security key
            </Button>
            {full && <span className="text-xs text-muted">You have {MAX_KEYS}, the most allowed. Remove one to add another.</span>}
          </div>
        )}
      </div>
      <Dialog
        open={adding}
        onClose={() => setAdding(false)}
        title={codesShown ? "Save your recovery codes" : "Add a security key or passkey"}
        dismissible={!codesShown}
      >
        {adding && (
          <SecurityKeyEnrollment
            needsPassword
            existingNames={keys.items.map((k) => k.name)}
            onConfirmed={(r) => {
              applySession(r.session);
              setCodesShown(r.recoveryCodes.length > 0);
              void added();
            }}
            onDone={() => {
              setAdding(false);
              setCodesShown(false);
            }}
            onCancel={() => setAdding(false)}
          />
        )}
      </Dialog>
      <RemoveKeyDialog
        target={removing}
        onClose={() => setRemoving(null)}
        onRemoved={async () => {
          setRemoving(null);
          await Promise.all([refresh(), added()]);
        }}
      />
    </Card>
  );
}

function RemoveKeyDialog({ target, onClose, onRemoved }: { target: SecurityKey | null; onClose: () => void; onRemoved: () => Promise<void> }) {
  const toast = useToast();
  const [password, setPassword] = useState("");
  const [name, setName] = useState("");
  const remove = useApiMutation((v: { id: string; password: string }) => api.post(`/auth/security-keys/${v.id}/remove`, { password: v.password }), {
    onSuccess: async () => {
      setPassword("");
      await onRemoved();
      toast.success(`${name} no longer signs you in.`);
    },
  });
  function close() {
    setPassword("");
    remove.reset();
    onClose();
  }
  return (
    <Dialog open={target !== null} onClose={close} title={target ? `Remove ${target.name}` : "Remove security key"}>
      {target && (
        <form
          onSubmit={(e) => {
            e.preventDefault();
            setName(target.name);
            remove.mutate({ id: target.id, password });
          }}
          className="flex flex-col gap-3.5"
        >
          <p className="text-sm">
            {target.name} will no longer sign you in to EasyRMM. The key itself, or the passkey in your password manager, is not changed; you can delete the
            passkey there too. Enter your password to continue.
          </p>
          <TextField
            label="Password"
            type="password"
            autoComplete="current-password"
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            error={fieldError(remove.error, "password")}
            required
            autoFocus
          />
          <InlineError error={remove.error} fields={["password"]} />
          <div className="flex justify-end gap-2">
            <Button onClick={close}>Cancel</Button>
            <Button type="submit" variant="danger" loading={remove.isPending} disabled={!password}>
              Remove key
            </Button>
          </div>
        </form>
      )}
    </Dialog>
  );
}

function RecoveryCodesDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const [password, setPassword] = useState("");
  const [codes, setCodes] = useState<string[] | null>(null);
  const generate = useApiMutation((pw: string) => api.post<RecoveryCodes>("/auth/mfa/recovery-codes", { password: pw }), {
    invalidate: ["/audit"],
    onSuccess: (res) => {
      setPassword("");
      setCodes(res.recoveryCodes);
    },
  });
  function close() {
    setPassword("");
    setCodes(null);
    generate.reset();
    onClose();
  }
  return (
    <Dialog open={open} onClose={close} title="New recovery codes" dismissible={codes === null}>
      {codes ? (
        <RecoveryCodesView codes={codes} onDone={close} doneLabel="Done" />
      ) : (
        <form
          onSubmit={(e) => {
            e.preventDefault();
            generate.mutate(password);
          }}
          className="flex flex-col gap-3.5"
        >
          <p className="text-sm">New codes replace all of your current recovery codes, used or not. Enter your password to continue.</p>
          <TextField
            label="Password"
            type="password"
            autoComplete="current-password"
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            error={fieldError(generate.error, "password")}
            required
            autoFocus
          />
          <InlineError error={generate.error} fields={["password"]} />
          <div className="flex justify-end gap-2">
            <Button onClick={close}>Cancel</Button>
            <Button type="submit" variant="primary" loading={generate.isPending} disabled={!password}>
              Create new codes
            </Button>
          </div>
        </form>
      )}
    </Dialog>
  );
}

/** Accounts at identity providers linked to this one (ADR-0034). Shown when single sign-on is set up or something is linked. */
function SingleSignOnCard() {
  const toast = useToast();
  const identities = useList<LinkedIdentity>("/auth/identities");
  const providers = useApi<{ providers: SsoButton[] }>("/auth/sso", undefined, { staleTime: 300_000 });
  const [unlinking, setUnlinking] = useState<LinkedIdentity | null>(null);
  const unlink = useApiMutation((i: LinkedIdentity) => api.del(`/auth/identities/${i.providerId}`), {
    invalidate: ["/auth/identities", "/audit"],
    onSuccess: (_, i) => {
      setUnlinking(null);
      toast.success(`Unlinked from ${i.providerName}.`);
    },
  });
  const offered = providers.data?.providers ?? [];
  if (identities.isPending || providers.isPending) return null;
  if (identities.isError) return <ErrorState error={identities.error} onRetry={() => void identities.refetch()} compact />;
  if (identities.items.length === 0 && offered.length === 0) return null;
  const unlinked = offered.filter((p) => !identities.items.some((i) => i.providerId === p.id));

  return (
    <Card title="Single sign-on">
      <div className="flex flex-col gap-3.5">
        {identities.items.length > 0 ? (
          <ul className="divide-y divide-line rounded-md border border-line">
            {identities.items.map((i) => (
              <li key={i.providerId} className="flex items-center gap-3 px-3 py-2.5">
                <LogIn className="size-4 shrink-0 text-muted" aria-hidden />
                <div className="min-w-0 flex-1 text-sm">
                  <p className="font-medium">
                    {i.providerName} <span className="font-normal text-muted">as {i.email}</span>
                  </p>
                  <p className="text-xs text-muted">
                    Linked {formatDateTime(i.createdAt)}
                    {i.lastUsedAt && (
                      <>
                        {" "}
                        · <span title={formatDateTime(i.lastUsedAt)}>last used {formatRelative(i.lastUsedAt)}</span>
                      </>
                    )}
                  </p>
                </div>
                <Button size="sm" variant="danger-ghost" onClick={() => setUnlinking(i)} aria-label={`Unlink ${i.providerName}`}>
                  Unlink
                </Button>
              </li>
            ))}
          </ul>
        ) : null}
        {unlinked.length > 0 && (
          <p className="text-sm text-muted">
            {unlinked.length === 1 ? `You can also sign in with ${unlinked[0]?.name}.` : `You can also sign in with ${unlinked.map((p) => p.name).join(" or ")}.`}{" "}
            Your account is linked the first time you use it, when the provider's email address is this account's.
          </p>
        )}
        <InlineError error={unlink.error} />
      </div>
      <ConfirmDialog
        open={unlinking !== null}
        onClose={() => setUnlinking(null)}
        onConfirm={() => unlinking && unlink.mutate(unlinking)}
        loading={unlink.isPending}
        error={unlink.error}
        title={`Unlink ${unlinking?.providerName ?? ""}?`}
        confirmLabel="Unlink"
      >
        This session stays signed in. Signing in with {unlinking?.providerName} again links the account again, if its email address is still this one.
      </ConfirmDialog>
    </Card>
  );
}

interface ApiKey {
  id: string;
  name: string;
  prefix: string;
  createdAt: string;
  lastUsedAt?: string;
  expiresAt?: string;
}

interface ApiKeyCreateResult {
  key: ApiKey;
  plaintext: string;
}

const MAX_API_KEYS = 25;

function APIKeysCard() {
  const toast = useToast();
  const keys = useList<ApiKey>("/api-keys");
  const [creating, setCreating] = useState(false);
  const [name, setName] = useState("");
  const [plaintext, setPlaintext] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const [revoking, setRevoking] = useState<ApiKey | null>(null);

  const create = useApiMutation(
    (n: string) => api.post<ApiKeyCreateResult>("/api-keys", { name: n }),
    {
      invalidate: ["/api-keys"],
      onSuccess: (res) => {
        setPlaintext(res.plaintext);
        setName("");
        toast.success("API key created.");
      },
    },
  );

  const revoke = useApiMutation(
    (id: string) => api.del(`/api-keys/${id}`),
    {
      invalidate: ["/api-keys"],
      onSuccess: () => {
        setRevoking(null);
        toast.success("API key revoked.");
      },
    },
  );

  function closeCreate() {
    setCreating(false);
    setPlaintext(null);
    setName("");
    setCopied(false);
    create.reset();
  }

  async function copyKey() {
    if (!plaintext) return;
    await navigator.clipboard.writeText(plaintext);
    setCopied(true);
    setTimeout(() => setCopied(false), 2000);
  }

  const full = keys.items.length >= MAX_API_KEYS;

  return (
    <Card title="API keys">
      <div className="flex flex-col gap-3.5">
        <p className="text-sm text-muted">
          API keys let scripts and tools call EasyRMM's API with your permissions. The key is shown once when created.
        </p>
        {keys.isPending ? (
          <Spinner />
        ) : keys.isError ? (
          <ErrorState error={keys.error} onRetry={() => void keys.refetch()} compact />
        ) : keys.items.length > 0 ? (
          <ul className="divide-y divide-line rounded-md border border-line">
            {keys.items.map((k) => (
              <li key={k.id} className="flex items-center gap-3 px-3 py-2.5">
                <KeyRound className="size-4 shrink-0 text-muted" aria-hidden />
                <div className="min-w-0 flex-1 text-sm">
                  <p className="font-medium">{k.name}</p>
                  <p className="text-xs text-muted">
                    <span className="font-mono">{k.prefix}…</span> · created {formatDateTime(k.createdAt)}
                    {k.lastUsedAt && (
                      <>
                        {" "}· <span title={formatDateTime(k.lastUsedAt)}>last used {formatRelative(k.lastUsedAt)}</span>
                      </>
                    )}
                    {k.expiresAt && <> · expires {formatDateTime(k.expiresAt)}</>}
                  </p>
                </div>
                <Button
                  size="sm"
                  variant="danger-ghost"
                  icon={<Trash2 className="size-3.5" aria-hidden />}
                  onClick={() => setRevoking(k)}
                  aria-label={`Revoke ${k.name}`}
                >
                  Revoke
                </Button>
              </li>
            ))}
          </ul>
        ) : (
          <p className="text-sm">No API keys yet.</p>
        )}
        <div className="flex flex-wrap items-center gap-3">
          <Button
            variant="secondary"
            icon={<Plus className="size-4" aria-hidden />}
            onClick={() => setCreating(true)}
            disabled={full || keys.isPending}
          >
            Create API key
          </Button>
          {full && <span className="text-xs text-muted">You have {MAX_API_KEYS}, the most allowed. Revoke one to create another.</span>}
        </div>
      </div>
      <Dialog open={creating} onClose={closeCreate} title={plaintext ? "Copy your API key" : "Create API key"} dismissible={!plaintext}>
        {plaintext ? (
          <div className="flex flex-col gap-3.5">
            <p className="text-sm">Copy this key now. You will not be able to see it again.</p>
            <div className="flex items-center gap-2 rounded-md border border-line bg-surface-sunken p-3">
              <code className="flex-1 break-all text-xs">{plaintext}</code>
              <Button size="sm" variant="ghost" icon={copied ? <Check className="size-3.5" aria-hidden /> : <Copy className="size-3.5" aria-hidden />} onClick={() => void copyKey()}>
                {copied ? "Copied" : "Copy"}
              </Button>
            </div>
            <div className="flex justify-end">
              <Button variant="primary" onClick={closeCreate}>Done</Button>
            </div>
          </div>
        ) : (
          <form
            onSubmit={(e) => {
              e.preventDefault();
              if (name.trim()) create.mutate(name.trim());
            }}
            className="flex flex-col gap-3.5"
          >
            <TextField
              label="Name"
              value={name}
              onChange={(e) => setName(e.target.value)}
              error={fieldError(create.error, "name")}
              hint="A label for this key, such as the tool or script using it."
              required
              maxLength={120}
              autoFocus
            />
            <InlineError error={create.error} fields={["name"]} />
            <div className="flex justify-end gap-2">
              <Button onClick={closeCreate}>Cancel</Button>
              <Button type="submit" variant="primary" loading={create.isPending} disabled={!name.trim()}>
                Create
              </Button>
            </div>
          </form>
        )}
      </Dialog>
      <ConfirmDialog
        open={revoking !== null}
        onClose={() => setRevoking(null)}
        onConfirm={() => revoking && revoke.mutate(revoking.id)}
        loading={revoke.isPending}
        error={revoke.error}
        title={`Revoke ${revoking?.name ?? ""}?`}
        confirmLabel="Revoke"
        tone="danger"
      >
        Any script or tool using this key will stop working immediately.
      </ConfirmDialog>
    </Card>
  );
}

function SessionsCard() {
  const { signOut } = useAuth();
  const navigate = useNavigate();
  const toast = useToast();
  const sessions = useList<SessionItem>("/auth/sessions");
  const revoke = useApiMutation((id: string) => api.del(`/auth/sessions/${id}`), {
    invalidate: ["/auth/sessions", "/audit"],
    onSuccess: () => toast.success("That session was signed out."),
  });

  return (
    <Card title="Signed-in sessions" className="xl:col-span-2" padded={false}>
      {sessions.isPending ? (
        <Spinner />
      ) : sessions.isError ? (
        <ErrorState error={sessions.error} onRetry={() => void sessions.refetch()} compact />
      ) : (
        <>
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th>Device</th>
                  <th>Address</th>
                  <th>Signed in</th>
                  <th>Last active</th>
                  <th>Expires</th>
                  <th className="text-right">
                    <span className="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {sessions.items.map((s) => (
                  <tr key={s.id}>
                    <td title={s.userAgent}>
                      {describeUserAgent(s.userAgent)}
                      {s.current && (
                        <Badge tone="accent" className="ml-2">
                          This browser
                        </Badge>
                      )}
                    </td>
                    <td className="font-mono text-xs whitespace-nowrap">{s.sourceIp ?? "—"}</td>
                    <td className="whitespace-nowrap text-muted">{formatDateTime(s.createdAt)}</td>
                    <td className="whitespace-nowrap text-muted" title={formatDateTime(s.lastSeenAt)}>
                      {formatRelative(s.lastSeenAt)}
                    </td>
                    <td className="whitespace-nowrap text-muted">{formatDateTime(s.expiresAt)}</td>
                    <td className="text-right">
                      {s.current ? (
                        <Button
                          size="sm"
                          variant="ghost"
                          icon={<LogOut className="size-3.5" aria-hidden />}
                          onClick={async () => {
                            await signOut();
                            navigate("/login", { replace: true });
                          }}
                        >
                          Sign out
                        </Button>
                      ) : (
                        <Button size="sm" variant="danger-ghost" loading={revoke.isPending && revoke.variables === s.id} onClick={() => revoke.mutate(s.id)}>
                          Sign out
                        </Button>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
          <InlineError error={revoke.error} />
          <p className="border-t border-line px-4 py-2.5 text-xs text-muted">
            Sessions end after a period without activity, and always at their expiry time. Changing your password signs out every other session.
          </p>
        </>
      )}
    </Card>
  );
}
