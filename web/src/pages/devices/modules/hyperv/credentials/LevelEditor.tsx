import { useState, type FormEvent } from "react";
import { Pencil, Plus, Star, Trash2 } from "lucide-react";
import { fieldError } from "../../../../../api/client";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Badge, Button, Card, InlineError, Segmented, Spinner, TextField } from "../../../../../components/ui";
import { formatDateTime, formatRelative } from "../../../../../lib/format";
import { accountText, LEVEL_TITLE, PURPOSE_CARD, PURPOSE_HINT, PURPOSE_TITLE, type AccountForm, type AccountRow, type AccountScope, type LevelSource, type Purpose } from "./accounts";

const EMPTY: AccountForm = { label: "", domain: "", username: "", password: "" };

/**
 * The accounts kept at one level (the computer, a group, a site or an organization): host accounts and remote desktop
 * accounts, each the person's own or shared with everyone who may use them there, several of each with one default
 * (ADR-0126; a computer's own credentials are one of each). With `purpose` the card holds that kind only, under its own
 * title. The same editor serves the Hyper-V tab, the organization's and site's Credentials tab and the group's page. A
 * password is typed once, goes to the server and is never shown again; every change asks for a second factor through the
 * API client.
 */
export function LevelEditor({ source, purpose: only }: { source: LevelSource; purpose?: Purpose }) {
  const [dialog, setDialog] = useState<{ purpose: Purpose; current: AccountRow | null; scope: AccountScope } | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [actionError, setActionError] = useState<unknown>(null);
  const toast = useToast();
  const level = source.level === "device" ? `${LEVEL_TITLE.device}: ${source.name}` : `${LEVEL_TITLE[source.level]}: ${source.name}`;
  const purposes = only ? [only] : source.purposes;
  const setDefault = source.setDefault;

  const act = async (key: string, done: string, run: () => Promise<unknown>) => {
    setBusy(key);
    setActionError(null);
    try {
      await run();
      toast.success(done);
    } catch (e) {
      setActionError(e);
    } finally {
      setBusy(null);
    }
  };

  return (
    <Card title={only ? PURPOSE_CARD[only] : level}>
      {source.pending ? (
        <Spinner />
      ) : (
        <div className="flex flex-col gap-4">
          {purposes.map((purpose) => {
            const rows = source.rows.filter((r) => r.purpose === purpose);
            const room = (scope: AccountScope) => !source.single || !rows.some((r) => r.scope === scope);
            return (
              <section key={purpose} aria-label={only ? PURPOSE_CARD[only] : `${PURPOSE_TITLE[purpose]} at ${level}`} className="flex flex-col gap-2">
                <div>
                  {!only && <h3 className="text-sm font-medium text-fg">{PURPOSE_TITLE[purpose]}</h3>}
                  <p className="text-xs text-muted">{PURPOSE_HINT[purpose]}</p>
                </div>
                {rows.length === 0 && <p className="text-sm text-muted">None saved here.</p>}
                {rows.map((r) => {
                  const may = r.scope === "shared" ? source.canManageShared : source.canSave;
                  return (
                    <div key={r.id} className="flex flex-wrap items-center justify-between gap-2 rounded-md border border-line p-2 text-sm">
                      <span className="min-w-0">
                        <span className="flex flex-wrap items-center gap-2">
                          <span className="truncate font-medium text-fg">{r.label}</span>
                          <Badge tone={r.scope === "shared" ? "accent" : "neutral"}>{r.scope === "shared" ? "Shared" : "Only you"}</Badge>
                          {r.isDefault && <Badge tone="ok">Default</Badge>}
                          {r.unused && <Badge tone="warn">not used for 180 days</Badge>}
                        </span>
                        <span className="block truncate font-mono text-xs text-muted">{accountText(r)}</span>
                        <span className="block text-xs text-subtle" title={r.lastUsedAt ? formatDateTime(r.lastUsedAt) : undefined}>
                          {r.lastUsedAt ? `Last used ${formatRelative(r.lastUsedAt)}` : "Not used yet"}
                        </span>
                      </span>
                      {may && (
                        <span className="flex shrink-0 flex-wrap gap-1.5">
                          {setDefault && !r.isDefault && (
                            <Button size="sm" icon={<Star className="size-3.5" aria-hidden />} aria-label={`Set ${r.label} as default`} loading={busy === `default:${r.id}`} onClick={() => void act(`default:${r.id}`, "Default account set.", () => setDefault(r))}>
                              Set as default
                            </Button>
                          )}
                          <Button size="sm" icon={<Pencil className="size-3.5" aria-hidden />} aria-label={`Edit ${r.label}`} onClick={() => setDialog({ purpose, current: r, scope: r.scope })}>
                            Edit
                          </Button>
                          <Button size="sm" variant="danger" icon={<Trash2 className="size-3.5" aria-hidden />} aria-label={`Delete ${r.label}`} loading={busy === `delete:${r.id}`} onClick={() => void act(`delete:${r.id}`, "Account deleted.", () => source.remove(r))}>
                            Delete
                          </Button>
                        </span>
                      )}
                    </div>
                  );
                })}
                <div className="flex flex-wrap gap-2">
                  {source.canSave && room("user") && (
                    <Button size="sm" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setDialog({ purpose, current: null, scope: "user" })}>
                      Add my own
                    </Button>
                  )}
                  {source.canManageShared && room("shared") && (
                    <Button size="sm" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setDialog({ purpose, current: null, scope: "shared" })}>
                      Add a shared account
                    </Button>
                  )}
                </div>
              </section>
            );
          })}
          {!source.sharedEnabled && purposes.length > 0 && <p className="text-xs text-muted">Shared accounts are off for this organization. An organization administrator turns them on in Remote access.</p>}
          <InlineError error={source.error ?? actionError} />
        </div>
      )}
      {dialog && <AccountDialog source={source} purpose={dialog.purpose} current={dialog.current} scope={dialog.scope} onClose={() => setDialog(null)} />}
    </Card>
  );
}

function AccountDialog({ source, purpose, current, scope, onClose }: { source: LevelSource; purpose: Purpose; current: AccountRow | null; scope: AccountScope; onClose: () => void }) {
  const toast = useToast();
  const [form, setForm] = useState<AccountForm>(current ? { ...EMPTY, label: current.label, domain: current.domain, username: current.username } : EMPTY);
  const [chosen, setChosen] = useState<AccountScope>(scope);
  const [error, setError] = useState<unknown>(null);
  const set = <K extends keyof AccountForm>(k: K, v: string) => setForm((f) => ({ ...f, [k]: v }));
  const canChoose = current === null && source.canSave && source.canManageShared && (!source.single || !source.rows.some((r) => r.purpose === purpose));
  // A change may leave the password out to keep the saved one; a new account, and a computer's own credential, need it.
  const needsPassword = current === null || source.single === true;

  const submit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);
    try {
      await source.save(purpose, chosen, { label: form.label.trim(), domain: form.domain.trim(), username: form.username.trim(), password: form.password }, current ?? undefined);
      // The password leaves the form as soon as it is sent.
      setForm((f) => ({ ...f, password: "" }));
      toast.success("Account saved.");
      onClose();
    } catch (err) {
      setError(err);
    }
  };

  return (
    <Dialog
      open
      onClose={onClose}
      title={`${current ? "Edit" : "Add"} ${purpose === "host" ? "a host" : "a remote desktop"} account`}
      description={`Kept at ${LEVEL_TITLE[source.level].toLowerCase()} ${source.name}. The password is stored encrypted on the server and cannot be read back.`}
      footer={
        <>
          <Button variant="ghost" onClick={onClose}>
            Cancel
          </Button>
          <Button variant="primary" type="submit" form="saved-account-form" loading={source.saving} disabled={!form.username.trim() || (needsPassword && !form.password)}>
            Save
          </Button>
        </>
      }
    >
      <form id="saved-account-form" onSubmit={(e) => void submit(e)} className="flex flex-col gap-3.5" autoComplete="off">
        {canChoose && (
          <Segmented
            label="Who can use it"
            value={chosen}
            onChange={setChosen}
            options={[
              { value: "user", label: "Only me" },
              { value: "shared", label: "Everyone here" },
            ]}
          />
        )}
        {chosen === "shared" && <Alert tone="info">Everyone who may use shared accounts here signs in with it without seeing it. Each use is recorded.</Alert>}
        <TextField label="Label" value={form.label} onChange={(e) => set("label", e.target.value)} error={fieldError(error, "label")} maxLength={100} hint="Optional. The user name is used when empty." />
        <TextField label="Domain" value={form.domain} onChange={(e) => set("domain", e.target.value)} error={fieldError(error, "domain")} maxLength={255} hint="Leave empty for a local account." />
        <TextField label="User name" value={form.username} onChange={(e) => set("username", e.target.value)} error={fieldError(error, "username")} required maxLength={255} autoFocus />
        <TextField label={current ? "New password" : "Password"} type="password" autoComplete="new-password" value={form.password} onChange={(e) => set("password", e.target.value)} error={fieldError(error, "password")} required={needsPassword} maxLength={1024} hint={needsPassword ? undefined : "Leave empty to keep the saved password."} />
        <InlineError error={error ?? source.saveError} fields={["label", "domain", "username", "password"]} />
        <Alert tone="info">Saving asks you to confirm with your authenticator app or security key.</Alert>
      </form>
    </Dialog>
  );
}
