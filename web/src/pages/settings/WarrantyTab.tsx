// Settings > Warranty (ADR-0118): the Dell and Lenovo warranty API credentials, and the date of the operating system
// lifecycle table this release carries.

import { useState, type FormEvent } from "react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { WarrantySettings, WarrantyVendor } from "../../api/assetTypes";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Badge, Button, Card, ErrorState, InlineError, SettingsGrid, Spinner, TextField } from "../../components/ui";
import { formatDate, formatDateTime } from "../../lib/format";

const PATH = "/settings/warranty";

const VENDORS: Record<WarrantyVendor["vendor"], { name: string; help: string; secret: string }> = {
  dell: {
    name: "Dell",
    help: "The API key and secret Dell gives with access to the Warranty API in TechDirect (techdirect.dell.com).",
    secret: "API secret",
  },
  lenovo: {
    name: "Lenovo",
    help: "The ClientID Lenovo gives for its warranty API; ask your Lenovo representative.",
    secret: "ClientID",
  },
};

export function WarrantyTab() {
  const q = useApi<WarrantySettings>(PATH);
  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;
  return (
    <>
      <p className="mb-4 max-w-3xl text-sm text-muted">
        With a maker&rsquo;s credentials entered, EasyRMM sends the serial number of each of that maker&rsquo;s assets to its warranty service, about once a month, and keeps what it says on the
        asset record. A date entered by hand always wins. HP offers no service EasyRMM may use: enter HP dates by hand.
      </p>
      <SettingsGrid>
        {q.data.vendors.map((v) => (
          <VendorCard key={v.vendor} vendor={v} />
        ))}
        <Card title="Operating system support dates">
          <p className="text-sm">
            This release carries the table dated <strong>{formatDate(q.data.tableDate)}</strong>. Updating EasyRMM brings a newer one.
          </p>
        </Card>
      </SettingsGrid>
    </>
  );
}

function VendorCard({ vendor }: { vendor: WarrantyVendor }) {
  const info = VENDORS[vendor.vendor];
  const toast = useToast();
  const [clientId, setClientId] = useState("");
  const [secret, setSecret] = useState("");
  const [removing, setRemoving] = useState(false);
  const save = useApiMutation(() => api.put(`${PATH}/${vendor.vendor}`, { clientId, secret }), {
    invalidate: [PATH, "/audit"],
    onSuccess: () => {
      setClientId("");
      setSecret("");
      toast.success(`${info.name} credentials saved. Lookups start within 15 minutes.`);
    },
  });
  const remove = useApiMutation(() => api.del(`${PATH}/${vendor.vendor}`), {
    invalidate: [PATH, "/audit"],
    onSuccess: () => {
      setRemoving(false);
      toast.success(`${info.name} credentials removed.`);
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    save.mutate(undefined);
  };
  const status = !vendor.configured
    ? { tone: "neutral" as const, label: "Not set up" }
    : vendor.lastError
      ? { tone: "danger" as const, label: "Failing" }
      : vendor.lastAt
        ? { tone: "ok" as const, label: "Working" }
        : { tone: "neutral" as const, label: "Not tried yet" };
  return (
    <Card title={`${info.name} warranty lookups`} actions={<Badge tone={status.tone}>{status.label}</Badge>}>
      <form onSubmit={submit} className="max-w-md space-y-3">
        <p className="text-sm text-muted">{info.help}</p>
        {vendor.lastAt && (
          <p className="text-sm">
            Last lookup {formatDateTime(vendor.lastAt)}
            {vendor.lastError ? `: ${vendor.lastError}.` : "."}
          </p>
        )}
        {vendor.vendor === "dell" && (
          <TextField label="API key" value={clientId} onChange={(e) => setClientId(e.target.value)} placeholder={vendor.clientId} autoComplete="off" maxLength={200} required error={fieldError(save.error, "clientId")} />
        )}
        <TextField label={info.secret} type="password" value={secret} onChange={(e) => setSecret(e.target.value)} autoComplete="new-password" maxLength={500} required error={fieldError(save.error, "secret")} />
        <InlineError error={save.error} />
        <div className="flex gap-2">
          <Button type="submit" variant="primary" loading={save.isPending}>
            {vendor.configured ? "Replace" : "Save"}
          </Button>
          {vendor.configured && <Button onClick={() => setRemoving(true)}>Remove</Button>}
        </div>
      </form>
      <ConfirmDialog
        open={removing}
        onClose={() => {
          setRemoving(false);
          remove.reset();
        }}
        onConfirm={() => remove.mutate(undefined)}
        title={`Remove ${info.name} credentials`}
        confirmLabel="Remove"
        tone="danger"
        loading={remove.isPending}
        error={remove.error}
      >
        <p>Lookups stop. Dates already received stay on the asset records and are no longer refreshed.</p>
      </ConfirmDialog>
    </Card>
  );
}
