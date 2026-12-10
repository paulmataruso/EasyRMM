import { useState, type FormEvent } from "react";
import { Pencil, Plus, Trash2 } from "lucide-react";
import { fieldError } from "../../../../../api/client";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Badge, Button, Card, InlineError, Segmented, Spinner, TextField } from "../../../../../components/ui";
import { accountText, LEVEL_TITLE, PURPOSE_HINT, PURPOSE_TITLE, type AccountForm, type AccountRow, type AccountScope, type LevelSource, type Purpose } from "./accounts";

const EMPTY: AccountForm = { label: "", domain: "", username: "", password: "" };

/**
 * The accounts kept at one level (the computer, a group, a site or an organization): a host account and a guest account, each
 * the person's own or one shared with everyone who may use them there. The same editor serves the Hyper-V tab, the
 * organization's Remote access tab and the site and group pages. A password is typed once, goes to the server and is never
 * shown again; saving and deleting ask for a second factor through the API client.
 */
export function LevelEditor({ source }: { source: LevelSource }) {
  const [dialog, setDialog] = useState<{ purpose: Purpose; current: AccountRow | null; scope: AccountScope } | null>(null);
  const [removing, setRemoving] = useState<string | null>(null);
  const [removeError, setRemoveError] = useState<unknown>(null);
  const toast = useToast();
  const title = source.level === "device" ? `${LEVEL_TITLE.device}: ${source.name}` : `${LEVEL_TITLE[source.level]}: ${source.name}`;

  const remove = async (row: AccountRow) => {
    setRemoving(row.id);
    setRemoveError(null);
    try {
      await source.remove(row);
      toast.success("Account deleted.");
    } catch (e) {
      setRemoveError(e);
    } finally {
      setRemoving(null);
    }
  };

  return (
    <Card title={title}>
      {source.pending ? (
        <Spinner />
      ) : (
        <div className="flex flex-col gap-4">
          {source.purposes.map((purpose) => {
            const rows = source.rows.filter((r) => r.purpose === purpose);
            const mine = rows.find((r) => r.scope === "user");
            const shared = rows.find((r) => r.scope === "shared");
            return (
              <section key={purpose} aria-label={`${PURPOSE_TITLE[purpose]} at ${title}`} className="flex flex-col gap-2">
                <div>
                  <h3 className="text-sm font-medium text-fg">{PURPOSE_TITLE[purpose]}</h3>
                  <p className="text-xs text-muted">{PURPOSE_HINT[purpose]}</p>
                </div>
                {rows.length === 0 && <p className="text-sm text-muted">None saved here.</p>}
                {rows.map((r) => (
                  <div key={r.id} className="flex items-center justify-between gap-2 rounded-md border border-line p-2 text-sm">
                    <span className="min-w-0">
                      <span className="flex items-center gap-2">
                        <span className="truncate font-medium text-fg">{r.label}</span>
                        <Badge tone={r.scope === "shared" ? "accent" : "neutral"}>{r.scope === "shared" ? "Shared" : "Only you"}</Badge>
                        {r.unused && <Badge tone="warn">not used for 180 days</Badge>}
                      </span>
                      <span className="block truncate font-mono text-xs text-muted">{accountText(r)}</span>
                    </span>
                    <span className="flex shrink-0 gap-1.5">
                      <Button size="sm" icon={<Pencil className="size-3.5" aria-hidden />} aria-label={`Replace ${r.label}`} onClick={() => setDialog({ purpose, current: r, scope: r.scope })}>
                        Replace
                      </Button>
                      <Button size="sm" variant="danger" icon={<Trash2 className="size-3.5" aria-hidden />} aria-label={`Delete ${r.label}`} loading={removing === r.id} onClick={() => void remove(r)}>
                        Delete
                      </Button>
                    </span>
                  </div>
                ))}
                <div className="flex flex-wrap gap-2">
                  {!mine && source.canSave && (
                    <Button size="sm" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setDialog({ purpose, current: null, scope: "user" })}>
                      Add my own
                    </Button>
                  )}
                  {!shared && source.canManageShared && (
                    <Button size="sm" icon={<Plus className="size-3.5" aria-hidden />} onClick={() => setDialog({ purpose, current: null, scope: "shared" })}>
                      Add a shared account
                    </Button>
                  )}
                </div>
              </section>
            );
          })}
          {!source.sharedEnabled && source.purposes.length > 0 && <p className="text-xs text-muted">Shared accounts are off for this organization. An organization administrator turns them on in Remote access.</p>}
          <InlineError error={source.error ?? removeError} />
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
  const canChoose = current === null && source.canSave && source.canManageShared;

  const submit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);
    try {
      await source.save(purpose, chosen, { label: form.label.trim(), domain: form.domain.trim(), username: form.username.trim(), password: form.password });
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
      title={`${current ? "Replace" : "Add"} ${purpose === "host" ? "a host" : "a guest"} account`}
      description={`Kept at ${LEVEL_TITLE[source.level].toLowerCase()} ${source.name}. The password is stored encrypted on the server and cannot be read back.`}
      footer={
        <>
          <Button variant="ghost" onClick={onClose}>
            Cancel
          </Button>
          <Button variant="primary" type="submit" form="saved-account-form" loading={source.saving} disabled={!form.username.trim() || !form.password}>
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
        <TextField label={current ? "New password" : "Password"} type="password" autoComplete="new-password" value={form.password} onChange={(e) => set("password", e.target.value)} error={fieldError(error, "password")} required maxLength={1024} />
        <InlineError error={error ?? source.saveError} fields={["label", "domain", "username", "password"]} />
        <Alert tone="info">Saving asks you to confirm with your authenticator app or security key.</Alert>
      </form>
    </Dialog>
  );
}
