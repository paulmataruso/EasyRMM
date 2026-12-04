import { useState } from "react";
import { CheckCircle2, Pencil, Plus, Trash2, XCircle } from "lucide-react";
import { api, fieldError } from "../../api/client";
import { useApi, useApiMutation, useOrganizations } from "../../api/hooks";
import type {
  Role,
  SamlGroupRule,
  SamlIdpMetadata,
  SamlProvider,
  SamlProviderInput,
  SamlSettings,
  SamlTestResult,
} from "../../api/types";
import { CopyButton } from "../../components/Copy";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import {
  Badge,
  Button,
  Card,
  Dot,
  EmptyState,
  ErrorState,
  InlineError,
  Mono,
  SelectField,
  Spinner,
  TableWrap,
  TextField,
  TextareaField,
} from "../../components/ui";

const KEYS = ["/settings/sso/saml", "/auth/sso", "/audit"];

const ROLES: { value: Role; label: string }[] = [
  { value: "super_admin", label: "Super administrator" },
  { value: "org_admin", label: "Organization administrator" },
  { value: "site_admin", label: "Site administrator" },
  { value: "technician", label: "Technician" },
  { value: "read_only", label: "Read only" },
];

/** Settings > Single sign-on: SAML 2.0 identity providers (Entra ID, Okta, Google Workspace and others). */
export function SamlSection() {
  const settings = useApi<SamlSettings>("/settings/sso/saml");
  const [editing, setEditing] = useState<SamlProvider | "new" | null>(null);
  const [deleting, setDeleting] = useState<SamlProvider | null>(null);
  const toast = useToast();
  const remove = useApiMutation(
    (p: SamlProvider) => api.del(`/settings/sso/saml/providers/${p.id}`),
    {
      invalidate: KEYS,
      onSuccess: (_, p) => {
        setDeleting(null);
        if (editing !== "new" && editing?.id === p.id) setEditing(null);
        toast.success(
          `${p.name} removed. Its links to EasyRMM accounts are forgotten.`,
        );
      },
    },
  );

  if (settings.isPending) return <Spinner />;
  if (settings.isError)
    return (
      <ErrorState
        error={settings.error}
        onRetry={() => void settings.refetch()}
      />
    );
  const { entityId, acsUrl, metadataUrl, providers } = settings.data;

  return (
    <div className="flex flex-col gap-5" id="saml">
      <Card title="SAML: service provider details">
        <div className="flex flex-col gap-2.5">
          <p className="text-sm text-muted">
            To sign people in with SAML 2.0 (Microsoft Entra ID, Okta, Google
            Workspace and others), create a SAML application at your identity
            provider with these values, or give it the metadata URL.
          </p>
          <dl className="grid gap-2 text-sm md:grid-cols-[10rem_1fr]">
            {(
              [
                ["Entity ID (audience)", entityId],
                ["Reply URL (ACS)", acsUrl],
                ["Metadata URL", metadataUrl],
              ] as const
            ).map(([label, value]) => (
              <div key={label} className="contents">
                <dt className="text-muted">{label}</dt>
                <dd className="flex flex-wrap items-center gap-2">
                  <Mono className="break-all">{value}</Mono>
                  <CopyButton text={value} />
                </dd>
              </div>
            ))}
          </dl>
        </div>
      </Card>

      {editing && (
        <SamlForm
          key={editing === "new" ? "new" : editing.id}
          provider={editing === "new" ? null : editing}
          onDone={() => setEditing(null)}
        />
      )}

      <SamlNamesCard providers={providers} />

      <Card
        title="SAML providers"
        padded={false}
        actions={
          editing === null && (
            <Button
              size="sm"
              variant="primary"
              icon={<Plus className="size-3.5" aria-hidden />}
              onClick={() => setEditing("new")}
            >
              Add SAML provider
            </Button>
          )
        }
      >
        <InlineError error={remove.error} />
        {providers.length === 0 ? (
          <EmptyState title="No SAML providers yet" compact>
            Add one to offer “Sign in with …” through SAML on the sign-in page.
          </EmptyState>
        ) : (
          <TableWrap className="rounded-none border-0">
            <table className="table-base">
              <thead>
                <tr>
                  <th>Provider</th>
                  <th className="hidden md:table-cell">Email domains</th>
                  <th className="hidden lg:table-cell">Accounts</th>
                  <th>State</th>
                  <th>
                    <span className="sr-only">Actions</span>
                  </th>
                </tr>
              </thead>
              <tbody>
                {providers.map((p) => (
                  <tr key={p.id}>
                    <td>
                      <p className="font-medium">{p.name}</p>
                      <p
                        className="max-w-md truncate text-xs text-muted"
                        title={p.entityId}
                      >
                        {p.entityId}
                      </p>
                    </td>
                    <td className="hidden md:table-cell">
                      {p.allowedDomains.join(", ")}
                    </td>
                    <td className="hidden text-muted lg:table-cell">
                      {p.jitProvisioning
                        ? "Created at first sign-in"
                        : "Existing only"}
                      {p.requireSso ? ", passwords off" : ""}
                    </td>
                    <td>
                      <Badge
                        tone={p.enabled ? "ok" : "neutral"}
                        icon={<Dot tone={p.enabled ? "ok" : "neutral"} />}
                      >
                        {p.enabled ? "On" : "Off"}
                      </Badge>
                    </td>
                    <td className="text-right whitespace-nowrap">
                      <Button
                        size="sm"
                        variant="ghost"
                        icon={<Pencil className="size-3.5" aria-hidden />}
                        onClick={() => setEditing(p)}
                        aria-label={`Edit ${p.name}`}
                      >
                        Edit
                      </Button>
                      <Button
                        size="sm"
                        variant="danger-ghost"
                        icon={<Trash2 className="size-3.5" aria-hidden />}
                        onClick={() => setDeleting(p)}
                        aria-label={`Remove ${p.name}`}
                      >
                        Remove
                      </Button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </TableWrap>
        )}
      </Card>

      <ConfirmDialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        onConfirm={() => deleting && remove.mutate(deleting)}
        loading={remove.isPending}
        error={remove.error}
        tone="danger"
        title={`Remove ${deleting?.name ?? ""}?`}
        confirmLabel="Remove"
      >
        Nobody can sign in through it any more, and its links to EasyRMM
        accounts are forgotten. Accounts it created stay, with no password.
        People already signed in stay signed in until their session ends.
      </ConfirmDialog>
    </div>
  );
}

function SamlForm({
  provider,
  onDone,
}: {
  provider: SamlProvider | null;
  onDone: () => void;
}) {
  const toast = useToast();
  const orgs = useOrganizations();
  const [form, setForm] = useState({
    name: provider?.name ?? "",
    metadataUrl: provider?.metadataUrl ?? "",
    entityId: provider?.entityId ?? "",
    ssoUrl: provider?.ssoUrl ?? "",
    sloUrl: provider?.sloUrl ?? "",
    certificate: provider?.certificate ?? "",
    mapEmail: provider?.attributeMapping.email ?? "",
    mapName: provider?.attributeMapping.name ?? "",
    mapGroups: provider?.attributeMapping.groups ?? "",
    domains: provider?.allowedDomains.join("\n") ?? "",
    rules: provider?.groupMapping ?? ([] as SamlGroupRule[]),
    jit: provider?.jitProvisioning ?? false,
    requireSso: provider?.requireSso ?? false,
    trustMfa: provider?.trustMfa ?? false,
    enabled: provider?.enabled ?? true,
  });
  const set = <K extends keyof typeof form>(k: K, v: (typeof form)[K]) =>
    setForm((f) => ({ ...f, [k]: v }));
  const setRule = (i: number, patch: Partial<SamlGroupRule>) =>
    set(
      "rules",
      form.rules.map((r, j) => (j === i ? { ...r, ...patch } : r)),
    );

  const read = useApiMutation(
    (url: string) =>
      api.post<SamlIdpMetadata>("/settings/sso/saml/metadata", { url }),
    {
      onSuccess: (md) => {
        setForm((f) => ({
          ...f,
          entityId: md.entityId,
          ssoUrl: md.ssoUrl,
          sloUrl: md.sloUrl,
          certificate: md.certificate,
        }));
        toast.success("Read the metadata. Check the values below, then save.");
      },
    },
  );
  const test = useApiMutation(() =>
    api.post<SamlTestResult>(
      `/settings/sso/saml/providers/${provider?.id}/test`,
    ),
  );
  const save = useApiMutation(
    (body: SamlProviderInput) =>
      provider
        ? api.put<SamlProvider>(
            `/settings/sso/saml/providers/${provider.id}`,
            body,
          )
        : api.post<SamlProvider>("/settings/sso/saml/providers", body),
    {
      invalidate: KEYS,
      onSuccess: (p) => {
        toast.success(
          provider
            ? `${p.name} saved.`
            : `${p.name} added. ${p.enabled ? "The sign-in page offers it now." : "Turn it on to offer it."}`,
        );
        onDone();
      },
    },
  );
  const err = (f: string) => fieldError(save.error, f);

  return (
    <Card title={provider ? `Edit ${provider.name}` : "Add a SAML provider"}>
      <form
        className="space-y-4"
        noValidate
        onSubmit={(e) => {
          e.preventDefault();
          save.mutate({
            name: form.name.trim(),
            metadataUrl: form.metadataUrl.trim(),
            entityId: form.entityId.trim(),
            ssoUrl: form.ssoUrl.trim(),
            sloUrl: form.sloUrl.trim(),
            certificate: form.certificate.trim(),
            attributeMapping: {
              email: form.mapEmail.trim(),
              name: form.mapName.trim(),
              groups: form.mapGroups.trim(),
            },
            groupMapping: form.rules.map((r) =>
              r.role === "super_admin" ? { group: r.group, role: r.role } : r,
            ),
            allowedDomains: form.domains
              .split(/[\s,;]+/)
              .map((d) => d.trim())
              .filter(Boolean),
            jitProvisioning: form.jit,
            requireSso: form.requireSso,
            trustMfa: form.trustMfa,
            enabled: form.enabled,
          });
        }}
      >
        <TextField
          label="Name"
          hint="The sign-in button says “Sign in with” this name."
          placeholder="Okta"
          value={form.name}
          onChange={(e) => set("name", e.target.value)}
          error={err("name")}
          maxLength={64}
          required
          autoFocus
        />

        <fieldset className="space-y-3 rounded-lg border border-line p-3">
          <legend className="px-1 text-sm font-medium">
            Identity provider
          </legend>
          <div className="flex flex-wrap items-end gap-2">
            <TextField
              className="min-w-64 flex-1"
              label="Metadata URL"
              hint="Paste it and read the metadata to fill in the rest, or enter the values by hand."
              placeholder="https://…/metadata"
              value={form.metadataUrl}
              onChange={(e) => set("metadataUrl", e.target.value)}
              error={
                err("metadataUrl") ?? fieldError(read.error, "metadataUrl")
              }
              inputMode="url"
              autoComplete="off"
              spellCheck={false}
            />
            <Button
              type="button"
              onClick={() => read.mutate(form.metadataUrl.trim())}
              loading={read.isPending}
              disabled={form.metadataUrl.trim() === ""}
            >
              Read metadata
            </Button>
          </div>
          <div className="grid grid-cols-1 gap-4 lg:grid-cols-2">
            <TextField
              label="Entity ID"
              value={form.entityId}
              onChange={(e) => set("entityId", e.target.value)}
              error={err("entityId")}
              spellCheck={false}
              required
            />
            <TextField
              label="Single sign-on URL"
              value={form.ssoUrl}
              onChange={(e) => set("ssoUrl", e.target.value)}
              error={err("ssoUrl")}
              inputMode="url"
              spellCheck={false}
              required
            />
            <TextField
              label="Single logout URL"
              hint="Optional. EasyRMM does not act on identity-provider logout yet."
              value={form.sloUrl}
              onChange={(e) => set("sloUrl", e.target.value)}
              error={err("sloUrl")}
              inputMode="url"
              spellCheck={false}
            />
          </div>
          <TextareaField
            label="Signing certificate"
            hint="PEM or base64. EasyRMM accepts assertions signed with it only."
            value={form.certificate}
            onChange={(e) => set("certificate", e.target.value)}
            error={err("certificate")}
            rows={4}
            spellCheck={false}
            className="font-mono text-xs"
            required
          />
        </fieldset>

        <TextareaField
          label="Email domains"
          hint="Only people whose email address is in one of these domains can sign in this way. One per line."
          placeholder="example.com"
          value={form.domains}
          onChange={(e) => set("domains", e.target.value)}
          error={err("allowedDomains")}
          rows={2}
          spellCheck={false}
        />

        <fieldset className="space-y-3 rounded-lg border border-line p-3">
          <legend className="px-1 text-sm font-medium">
            Attribute mapping
          </legend>
          <p className="text-xs text-muted">
            Names of the assertion attributes. Leave one empty and EasyRMM tries
            the usual names (email, mail, displayName, groups, and the Microsoft
            claim URIs).
          </p>
          <div className="grid grid-cols-1 gap-4 lg:grid-cols-3">
            <TextField
              label="Email"
              placeholder="email"
              value={form.mapEmail}
              onChange={(e) => set("mapEmail", e.target.value)}
              spellCheck={false}
            />
            <TextField
              label="Display name"
              placeholder="displayName"
              value={form.mapName}
              onChange={(e) => set("mapName", e.target.value)}
              spellCheck={false}
            />
            <TextField
              label="Groups"
              placeholder="groups"
              value={form.mapGroups}
              onChange={(e) => set("mapGroups", e.target.value)}
              spellCheck={false}
            />
          </div>
          <InlineError error={save.error} fields={["attributeMapping"]} />
        </fieldset>

        <fieldset className="space-y-3 rounded-lg border border-line p-3">
          <legend className="px-1 text-sm font-medium">
            Group to role mapping
          </legend>
          <p className="text-xs text-muted">
            People in a group get its role when their account is created at
            their first sign-in. Match the group value the assertion carries
            (for Entra ID, the group's object ID).
          </p>
          {form.rules.map((r, i) => (
            <div
              key={i}
              className="grid grid-cols-1 items-end gap-2 md:grid-cols-[1fr_12rem_12rem_auto]"
            >
              <TextField
                label={
                  i === 0 ? "Group" : <span className="sr-only">Group</span>
                }
                value={r.group}
                onChange={(e) => setRule(i, { group: e.target.value })}
                spellCheck={false}
              />
              <SelectField
                label={i === 0 ? "Role" : <span className="sr-only">Role</span>}
                value={r.role}
                onChange={(e) =>
                  setRule(i, {
                    role: e.target.value as Role,
                    organizationId:
                      e.target.value === "super_admin"
                        ? undefined
                        : r.organizationId,
                  })
                }
              >
                {ROLES.map((o) => (
                  <option key={o.value} value={o.value}>
                    {o.label}
                  </option>
                ))}
              </SelectField>
              {r.role === "super_admin" ? (
                <p className="pb-2 text-sm text-muted">All organizations</p>
              ) : (
                <SelectField
                  label={
                    i === 0 ? (
                      "Organization"
                    ) : (
                      <span className="sr-only">Organization</span>
                    )
                  }
                  value={r.organizationId ?? ""}
                  onChange={(e) =>
                    setRule(i, { organizationId: e.target.value || undefined })
                  }
                >
                  <option value="">Choose…</option>
                  {orgs.items.map((o) => (
                    <option key={o.id} value={o.id}>
                      {o.name}
                    </option>
                  ))}
                </SelectField>
              )}
              <Button
                type="button"
                variant="danger-ghost"
                size="sm"
                icon={<Trash2 className="size-3.5" aria-hidden />}
                aria-label={`Remove rule ${i + 1}`}
                onClick={() =>
                  set(
                    "rules",
                    form.rules.filter((_, j) => j !== i),
                  )
                }
              >
                Remove
              </Button>
            </div>
          ))}
          <InlineError error={save.error} fields={["groupMapping"]} />
          <Button
            type="button"
            size="sm"
            icon={<Plus className="size-3.5" aria-hidden />}
            onClick={() =>
              set("rules", [...form.rules, { group: "", role: "technician" }])
            }
          >
            Add rule
          </Button>
        </fieldset>

        <fieldset className="space-y-3">
          <legend className="sr-only">Options</legend>
          <label className="flex items-start gap-2.5 text-sm">
            <input
              type="checkbox"
              checked={form.enabled}
              onChange={(e) => set("enabled", e.target.checked)}
              className="mt-0.5 size-4 accent-accent"
            />
            <span>
              <span className="font-medium">Offer it on the sign-in page</span>
              <span className="block text-muted">
                Off stops new sign-ins through it and keeps the settings and
                links.
              </span>
            </span>
          </label>
          <label className="flex items-start gap-2.5 text-sm">
            <input
              type="checkbox"
              checked={form.jit}
              onChange={(e) => set("jit", e.target.checked)}
              className="mt-0.5 size-4 accent-accent"
            />
            <span>
              <span className="font-medium">
                Create accounts at first sign-in
              </span>
              <span className="block text-muted">
                A person with no EasyRMM account gets one, with the roles their
                groups map to. People whose groups match no rule are refused.
              </span>
            </span>
          </label>
          <label className="flex items-start gap-2.5 text-sm">
            <input
              type="checkbox"
              checked={form.requireSso}
              onChange={(e) => set("requireSso", e.target.checked)}
              className="mt-0.5 size-4 accent-accent"
            />
            <span>
              <span className="font-medium">Require single sign-on</span>
              <span className="block text-muted">
                Password sign-in is refused for everyone while this is on,
                except super administrators, who keep it in case the identity
                provider is down.
              </span>
              <span className="block text-xs text-danger">
                {fieldError(save.error, "requireSso")}
              </span>
            </span>
          </label>
          <label className="flex items-start gap-2.5 text-sm">
            <input
              type="checkbox"
              checked={form.trustMfa}
              onChange={(e) => set("trustMfa", e.target.checked)}
              className="mt-0.5 size-4 accent-accent"
            />
            <span>
              <span className="font-medium">
                It requires multi-factor authentication
              </span>
              <span className="block text-muted">
                People who sign in through it skip EasyRMM's own second factor.
                Turn it on only if the provider enforces MFA for everyone.
              </span>
            </span>
          </label>
        </fieldset>

        {test.data && (
          <ul
            className="space-y-1 rounded-lg border border-line p-3 text-sm"
            aria-label="Connection test"
          >
            {test.data.checks.map((c) => (
              <li key={c.name} className="flex items-start gap-2">
                {c.ok ? (
                  <CheckCircle2 className="mt-0.5 size-4 text-ok" aria-hidden />
                ) : (
                  <XCircle className="mt-0.5 size-4 text-danger" aria-hidden />
                )}
                <span>
                  <span className="font-medium">{c.name}.</span>{" "}
                  <span className="text-muted">{c.detail}</span>
                </span>
              </li>
            ))}
          </ul>
        )}
        <InlineError error={test.error} />
        <InlineError error={read.error} fields={["metadataUrl"]} />
        <InlineError
          error={save.error}
          fields={[
            "name",
            "metadataUrl",
            "entityId",
            "ssoUrl",
            "sloUrl",
            "certificate",
            "allowedDomains",
            "groupMapping",
            "attributeMapping",
            "requireSso",
          ]}
        />
        <div className="flex flex-wrap items-center justify-between gap-2 border-t border-line pt-4">
          <div>
            {provider && (
              <Button
                type="button"
                onClick={() => test.mutate(undefined)}
                loading={test.isPending}
              >
                Test connection
              </Button>
            )}
          </div>
          <div className="flex gap-2">
            <Button
              type="button"
              variant="ghost"
              onClick={onDone}
              disabled={save.isPending}
            >
              Cancel
            </Button>
            <Button type="submit" variant="primary" loading={save.isPending}>
              {provider ? "Save" : "Add provider"}
            </Button>
          </div>
        </div>
      </form>
    </Card>
  );
}

/**
 * Entity ID and assertion consumer URL by console name (ADR-0061). An identity provider takes a name's URL only once
 * an administrator registered it there; a sign-in that completes at the name confirms it. Shown only when the console
 * has more than one name.
 */
export function SamlNamesCard({ providers }: { providers: SamlProvider[] }) {
  const rows = providers.filter((p) => (p.names?.length ?? 0) > 1);
  if (rows.length === 0) return null;
  return (
    <Card title="SAML by name">
      <div className="flex flex-col gap-4 text-sm" data-testid="saml-names">
        <p className="text-muted">
          The console has more than one name, and each has its own entity ID and assertion consumer URL. Register them at the identity provider, then press
          Test to sign in there. People can sign in through a provider at a name only once that has worked.
        </p>
        {rows.map((p) => (
          <div key={p.id}>
            <p className="font-medium">{p.name}</p>
            <ul className="mt-1 flex flex-col gap-1.5">
              {(p.names ?? []).map((n) => (
                <li key={n.origin} className="flex flex-wrap items-center gap-2">
                  <span className="text-muted">Entity ID</span>
                  <Mono className="break-all">{n.entityId}</Mono>
                  <span className="text-muted">Assertion consumer URL</span>
                  <Mono className="break-all">{n.acsUrl}</Mono>
                  <CopyButton text={n.acsUrl} />
                  {n.confirmed ? (
                    <Badge tone="ok">Works</Badge>
                  ) : (
                    <>
                      <Badge tone="neutral">Not tested</Badge>
                      <a className="text-accent underline" href={`${n.origin}/api/v1/auth/saml/${p.id}/start?test=1`}>
                        Test at {n.origin.replace(/^https:\/\//, "")}
                      </a>
                    </>
                  )}
                </li>
              ))}
            </ul>
          </div>
        ))}
      </div>
    </Card>
  );
}
