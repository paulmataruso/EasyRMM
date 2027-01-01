import { useEffect, useState, type FormEvent } from "react";
import { Copy } from "lucide-react";
import { api } from "../../api/client";
import { useAuth } from "../../auth/AuthContext";
import { useApi, useApiMutation, useOrganizations } from "../../api/hooks";
import { useToast } from "../../components/Toast";
import type { SupportPortalSettings } from "../../api/types";
import { Button, Card, ErrorState, Field, InlineError, SelectField, Spinner, TextField, TextareaField } from "../../components/ui";

/** The headline and message the public Instant Support page shows; the server refuses more. */
export const MAX_HEADLINE = 60;
export const MAX_PORTAL_MESSAGE = 300;

/**
 * Settings: the Instant Support portal — a standing public page break-fix clients are sent to, to start remote support
 * without a technician making a link first. One page for the whole server; its ad-hoc sessions are filed under the
 * chosen organization. The page serves the same run-once program as Quick Assist and wears the same Quick Assist
 * branding. Whoever may change server-wide settings changes it.
 */
export function SupportPortalCard() {
  const { can } = useAuth();
  const toast = useToast();
  const editable = can("settings.manage");
  const q = useApi<SupportPortalSettings>("/support-portal/settings");
  const orgs = useOrganizations();
  const [enabled, setEnabled] = useState(false);
  const [organizationId, setOrganizationId] = useState("");
  const [headline, setHeadline] = useState("");
  const [message, setMessage] = useState("");
  const [copied, setCopied] = useState(false);

  useEffect(() => {
    if (q.data) {
      setEnabled(q.data.enabled);
      setOrganizationId(q.data.organizationId ?? "");
      setHeadline(q.data.headline);
      setMessage(q.data.message);
    }
  }, [q.data]);

  const save = useApiMutation(
    (body: { enabled: boolean; organizationId: string | null; headline: string; message: string }) =>
      api.put<SupportPortalSettings>("/support-portal/settings", body),
    {
      invalidate: ["/support-portal"],
      onSuccess: () => toast.success("Saved. The portal shows it."),
    },
  );

  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;

  const headlineLong = [...headline].length > MAX_HEADLINE;
  const messageLong = [...message].length > MAX_PORTAL_MESSAGE;
  const dirty =
    enabled !== q.data.enabled ||
    organizationId !== (q.data.organizationId ?? "") ||
    headline !== q.data.headline ||
    message !== q.data.message;
  // Turning the portal on needs an organization to file the sessions under.
  const needsOrg = enabled && organizationId === "";
  const canSave = editable && dirty && !headlineLong && !messageLong && !needsOrg;

  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (canSave) save.mutate({ enabled, organizationId: organizationId || null, headline, message });
  };

  return (
    <Card title="Instant Support portal" ariaLabel="Instant Support portal">
      <form onSubmit={submit} className="max-w-xl space-y-4">
        <p className="text-sm text-muted">
          A standing page you send break-fix clients to, so they can start remote support without you making a link
          first. It serves the same small run-once program as Quick Assist — nothing is installed, and it removes itself
          when the session ends.
        </p>
        <label className="flex items-start gap-2.5 text-sm">
          <input
            type="checkbox"
            className="mt-0.5 size-4 accent-accent"
            checked={enabled}
            disabled={!editable}
            onChange={(e) => setEnabled(e.target.checked)}
          />
          <span>
            <span className="font-medium">Turn the Instant Support portal on</span>
            <span className="block text-muted">While it is off, the public page is closed and no new break-fix sessions can start from it.</span>
          </span>
        </label>
        <SelectField
          label="Where break-fix sessions land"
          value={organizationId}
          disabled={!editable || orgs.isLoading}
          onChange={(e) => setOrganizationId(e.target.value)}
          hint="Sessions from the portal are filed under this organization."
          error={needsOrg ? "Choose an organization before turning the portal on." : undefined}
        >
          <option value="">Choose an organization</option>
          {orgs.items.map((o) => (
            <option key={o.id} value={o.id}>
              {o.name}
            </option>
          ))}
        </SelectField>
        <TextField
          label="Headline"
          value={headline}
          disabled={!editable}
          maxLength={MAX_HEADLINE + 20}
          onChange={(e) => setHeadline(e.target.value)}
          hint={`${[...headline].length} of ${MAX_HEADLINE}. Shown large on the public page.`}
          error={headlineLong ? `Use at most ${MAX_HEADLINE} characters.` : undefined}
        />
        <TextareaField
          label="Message"
          rows={3}
          value={message}
          disabled={!editable}
          maxLength={MAX_PORTAL_MESSAGE + 50}
          onChange={(e) => setMessage(e.target.value)}
          hint={`${[...message].length} of ${MAX_PORTAL_MESSAGE}. A short line under the headline.`}
          error={messageLong ? `Use at most ${MAX_PORTAL_MESSAGE} characters.` : undefined}
        />
        <p className="text-sm text-muted">
          The portal wears the same logo and branding as the Quick Assist splash — change them on the Quick Assist splash
          card.
        </p>
        <Field label="Public link" hint="Send this to break-fix clients.">
          <div className="flex gap-2">
            <input
              readOnly
              aria-label="Public link"
              className="input flex-1 font-mono text-sm"
              value={q.data.url}
              onFocus={(e) => e.currentTarget.select()}
            />
            <Button
              type="button"
              variant="secondary"
              disabled={!q.data.url}
              onClick={() => {
                void navigator.clipboard?.writeText(q.data.url).then(() => setCopied(true));
              }}
            >
              <Copy className="size-4" aria-hidden /> {copied ? "Copied" : "Copy"}
            </Button>
          </div>
        </Field>
        {save.error && <InlineError error={save.error} />}
        {editable && (
          <Button type="submit" disabled={!canSave || save.isPending}>
            Save portal
          </Button>
        )}
      </form>
    </Card>
  );
}
