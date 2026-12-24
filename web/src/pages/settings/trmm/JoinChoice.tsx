// The preview's choices (ADR-0123, section 3): each TRMM client's default organization for its new sites, and where
// each TRMM site goes: a new site in any organization, or any existing site. A linked one has no choice and renders
// nothing.

import { useId, useState } from "react";
import type { Organization, Site } from "../../../api/types";
import { Field, Input, SelectField } from "../../../components/ui";
import type { PlanOrg, PlanSite } from "./api";

const SEARCH = "search";
/** NewSiteOrganizations' value for the organization named after the client. */
export const NEW_ORGANIZATION = "new";

/** Names as the server compares them: trimmed, single spaces, ignoring case. */
const norm = (s: string) => s.trim().replace(/\s+/g, " ").toLowerCase();

/** An organization select with a search: fixed entries, the one chosen, and any other found by name. */
function OrganizationSelect({ label, value, fixed, chosenLabel, organizations, onPick, disabled, error, hint }: {
  label: string;
  value: string;
  fixed: { value: string; label: string }[];
  chosenLabel: (name: string) => string;
  organizations: Organization[];
  onPick: (value: string) => void;
  disabled: boolean;
  error?: string;
  hint?: string;
}) {
  const [picking, setPicking] = useState(false);
  const [query, setQuery] = useState("");
  const searchId = useId();
  const listed = fixed.some((o) => o.value === value);
  const q = norm(query);
  const shown = organizations.filter((o) => o.id !== value && norm(o.name).includes(q));
  function pick(v: string) {
    setPicking(false);
    setQuery("");
    onPick(v);
  }
  return (
    <div className="max-w-sm space-y-2">
      <SelectField
        label={label}
        value={picking ? SEARCH : value}
        disabled={disabled}
        error={error}
        hint={hint}
        onChange={(e) => {
          if (e.target.value === SEARCH) setPicking(true);
          else pick(e.target.value);
        }}
      >
        {fixed.map((o) => (
          <option key={o.value} value={o.value}>
            {o.label}
          </option>
        ))}
        {!listed && <option value={value}>{chosenLabel(organizations.find((o) => o.id === value)?.name ?? "")}</option>}
        <option value={SEARCH}>Another organization…</option>
      </SelectField>
      {picking && (
        <Field label="Search organizations" htmlFor={searchId}>
          <Input id={searchId} type="search" value={query} onChange={(e) => setQuery(e.target.value)} autoFocus />
          <ul aria-label="Organizations" className="max-h-64 divide-y divide-line overflow-y-auto rounded-md border border-line bg-surface">
            {shown.length === 0 && <li className="px-3 py-2 text-sm text-muted">No other organization matches.</li>}
            {shown.map((o) => (
              <li key={o.id}>
                <button type="button" className="w-full px-3 py-2 text-left text-sm hover:bg-hover" disabled={disabled} onClick={() => pick(o.id)}>
                  {o.name}
                </button>
              </li>
            ))}
          </ul>
        </Field>
      )}
    </div>
  );
}

/** The name of the client's default organization, also while the plan shown was read with another choice. */
function defaultName(org: PlanOrg, organizations: Organization[], value: string | undefined): string {
  if (value) return organizations.find((o) => o.id === value)?.name ?? org.name;
  if (!org.chosen) return org.name;
  return organizations.find((o) => norm(o.name) === norm(org.trmmName))?.name ?? org.trmmName;
}

export function DefaultOrganization({ org, organizations, value, onChange, disabled, error }: {
  org: PlanOrg;
  organizations: Organization[];
  value: string | undefined;
  onChange: (id: string | undefined) => void;
  disabled: boolean;
  error: string | undefined;
}) {
  if (org.action === "linked") return null;
  const same = organizations.find((o) => norm(o.name) === norm(org.trmmName));
  const automatic = !value && !org.chosen ? org.action === "join" : Boolean(same);
  const name = !value && !org.chosen ? org.name : (same?.name ?? org.trmmName);
  return (
    <OrganizationSelect
      label={`Default organization for TRMM client ${org.trmmName}`}
      value={value ?? ""}
      fixed={[{ value: "", label: automatic ? `Join «${name}»` : `Create «${name}»` }]}
      chosenLabel={(n) => `Join «${n || org.name}»`}
      organizations={organizations.filter((o) => o.id !== same?.id)}
      onPick={(v) => onChange(v || undefined)}
      disabled={disabled}
      error={error}
      hint={org.action === "create" && !org.used ? "No new site uses it, so it is not made." : "For its new sites."}
    />
  );
}

export function SiteDestination({ org, site, organizations, sites, defaultChoice, siteChoice, newChoice, onSite, onNew, disabled, siteError, newError }: {
  org: PlanOrg;
  site: PlanSite;
  organizations: Organization[];
  sites: Site[];
  defaultChoice: string | undefined;
  siteChoice: string | undefined;
  newChoice: string | undefined;
  onSite: (id: string | undefined) => void;
  onNew: (organization: string | undefined) => void;
  disabled: boolean;
  siteError: string | undefined;
  newError: string | undefined;
}) {
  const [existing, setExisting] = useState(Boolean(siteChoice));
  const [pickedOrg, setPickedOrg] = useState<string>();
  if (site.action === "linked") return null;
  const siteOrg = pickedOrg ?? sites.find((s) => s.id === siteChoice)?.organizationId ?? "";
  const inOrg = sites.filter((s) => s.organizationId === siteOrg);
  const same = organizations.find((o) => norm(o.name) === norm(org.trmmName));
  // A new site of a name its organization has joins that site.
  const joinsByName = !siteChoice && !site.chosen && site.action === "join";
  const byDefault = defaultName(org, organizations, defaultChoice);
  // Where the default is another organization, one named after the client can still be made for this site.
  const offerNew = !same && (Boolean(defaultChoice) || org.action === "linked");
  return (
    <div className="space-y-2">
      <SelectField
        className="max-w-sm"
        label={`Destination for TRMM site ${site.trmmName}`}
        value={existing ? "existing" : "new"}
        disabled={disabled}
        onChange={(e) => {
          const next = e.target.value === "existing";
          setExisting(next);
          if (!next && siteChoice) onSite(undefined);
        }}
      >
        <option value="new">{joinsByName ? `Join «${site.name}», the site of that name` : `Create new site «${site.trmmName}»`}</option>
        <option value="existing">Existing site…</option>
      </SelectField>
      {existing ? (
        <>
          <OrganizationSelect
            label={`Organization of the existing site for ${site.trmmName}`}
            value={siteOrg}
            fixed={[{ value: "", label: "Choose an organization…" }]}
            chosenLabel={(n) => n}
            organizations={organizations}
            onPick={(v) => {
              setPickedOrg(v);
              if (siteChoice) onSite(undefined);
            }}
            disabled={disabled}
          />
          <SelectField
            className="max-w-sm"
            label={`Existing site for ${site.trmmName}`}
            value={siteChoice ?? ""}
            disabled={disabled || !siteOrg}
            error={siteError}
            onChange={(e) => onSite(e.target.value || undefined)}
          >
            <option value="">Choose a site…</option>
            {siteChoice && !inOrg.some((s) => s.id === siteChoice) && <option value={siteChoice}>{site.name}</option>}
            {inOrg.map((s) => (
              <option key={s.id} value={s.id}>
                {s.name}
              </option>
            ))}
          </SelectField>
        </>
      ) : (
        <OrganizationSelect
          label={`Organization for the new site ${site.trmmName}`}
          value={newChoice ?? ""}
          fixed={[
            { value: "", label: `«${byDefault}», the client’s default` },
            ...(offerNew ? [{ value: NEW_ORGANIZATION, label: `New organization «${org.trmmName}»` }] : []),
          ]}
          chosenLabel={(n) => n || site.organizationName}
          organizations={organizations}
          onPick={(v) => onNew(v || undefined)}
          disabled={disabled}
          error={newError}
        />
      )}
    </div>
  );
}
