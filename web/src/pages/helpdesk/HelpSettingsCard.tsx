// Get help on an organization or a site (ADR-0121): whether the button is on the computers there, and what it says.
import { useEffect, useState, type FormEvent } from "react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { useToast } from "../../components/Toast";
import { Button, Card, ErrorState, InlineError, SelectField, Spinner, TextField } from "../../components/ui";
import { plural } from "../../lib/format";
import type { HelpSettings, HelpSiteSettings } from "./types";

const LABEL_HINT = "Up to 30 characters. Empty shows Get help.";
const INTRO = "A button on the computer's EasyPatch tray icon where a person writes what they need help with and may add a screenshot.";

export function HelpSettingsCard({ organizationId }: { organizationId: string }) {
  const path = `/organizations/${organizationId}/help-settings`;
  const q = useApi<HelpSettings>(path);
  return (
    <Card title="Get help">
      {q.isPending ? <Spinner /> : q.isError ? <ErrorState error={q.error} onRetry={() => void q.refetch()} compact /> : <OrgForm path={path} settings={q.data} />}
    </Card>
  );
}

function OrgForm({ path, settings }: { path: string; settings: HelpSettings }) {
  const toast = useToast();
  const [enabled, setEnabled] = useState(settings.enabled);
  const [label, setLabel] = useState(settings.label);
  const [servers, setServers] = useState(settings.includeServers);
  const [days, setDays] = useState(String(settings.screenshotDays));
  const save = useApiMutation(() => api.put(path, { enabled, label, includeServers: servers, screenshotDays: Number(days) }), {
    invalidate: [path],
    onSuccess: () => toast.success("Saved."),
  });
  const d = settings.devices;
  return (
    <form
      className="flex max-w-xl flex-col gap-3"
      onSubmit={(e: FormEvent) => {
        e.preventDefault();
        save.mutate(undefined);
      }}
    >
      <p className="text-sm text-muted">{INTRO} Requests arrive under Help requests.</p>
      <label className="flex items-center gap-2 text-sm">
        <input type="checkbox" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} />
        Show the button on this organization's computers
      </label>
      <label className="flex items-center gap-2 text-sm">
        <input type="checkbox" checked={servers} onChange={(e) => setServers(e.target.checked)} />
        On servers too
      </label>
      <TextField label="Button text" hint={LABEL_HINT} value={label} maxLength={30} onChange={(e) => setLabel(e.target.value)} />
      <TextField label="Days to keep screenshots" type="number" min={1} max={365} required value={days} onChange={(e) => setDays(e.target.value)} />
      <p className="text-sm text-muted">
        {plural(d.ready, "Windows computer")} can show it. {d.unavailable} cannot yet (no EasyPatch agent linked, or an EasyRMM agent that needs updating).{" "}
        {d.unsupported} run Linux or macOS, where Get help is not available. A computer shows the button once its EasyPatch agent is up to date too.
      </p>
      <InlineError error={save.error} />
      <div>
        <Button type="submit" variant="primary" loading={save.isPending}>
          Save Get help
        </Button>
      </div>
    </form>
  );
}

export function SiteHelpSettingsCard({ siteId }: { siteId: string }) {
  const path = `/sites/${siteId}/help-settings`;
  const q = useApi<HelpSiteSettings>(path);
  return (
    <Card title="Get help">
      {q.isPending ? <Spinner /> : q.isError ? <ErrorState error={q.error} onRetry={() => void q.refetch()} compact /> : <SiteForm path={path} settings={q.data} />}
    </Card>
  );
}

function SiteForm({ path, settings }: { path: string; settings: HelpSiteSettings }) {
  const toast = useToast();
  const [mode, setMode] = useState(settings.mode);
  const [label, setLabel] = useState(settings.label);
  useEffect(() => {
    setMode(settings.mode);
    setLabel(settings.label);
  }, [settings.mode, settings.label]);
  const save = useApiMutation(() => api.put(path, { mode, label }), { invalidate: [path], onSuccess: () => toast.success("Saved.") });
  return (
    <form
      className="flex max-w-xl flex-col gap-3"
      onSubmit={(e: FormEvent) => {
        e.preventDefault();
        save.mutate(undefined);
      }}
    >
      <p className="text-sm text-muted">{INTRO}</p>
      <SelectField label="At this site" value={mode} onChange={(e) => setMode(e.target.value as HelpSiteSettings["mode"])}>
        <option value="inherit">Same as the organization</option>
        <option value="on">On</option>
        <option value="off">Off</option>
      </SelectField>
      <TextField label="Button text" hint="Up to 30 characters. Empty uses the organization's." value={label} maxLength={30} onChange={(e) => setLabel(e.target.value)} />
      <p className="text-sm text-muted">Now {settings.effective ? "on" : "off"} at this site.</p>
      <InlineError error={save.error} />
      <div>
        <Button type="submit" variant="primary" loading={save.isPending}>
          Save Get help
        </Button>
      </div>
    </form>
  );
}
