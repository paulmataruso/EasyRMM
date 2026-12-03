// The assets a page is about (ADR-0066, slice 2), shown under the page and changed by people who may edit it, and the
// pages an asset has, shown on the asset. A link is not a version of the page: changing it never makes a save stale.

import { useEffect, useState } from "react";
import { Link } from "react-router";
import { Link2 } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Asset } from "../../api/assetTypes";
import type { DocPage, PageAssetRef } from "../../api/pageTypes";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, Card, EmptyState, ErrorState, InlineError, Spinner, TextField } from "../../components/ui";

const MAX_LINKS = 50;

/** The card under a page: which assets it links to, with *Change* for those who may edit it. */
export function PageAssetLinks({ pageId, organizationId, canManage }: { pageId: string; organizationId: string; canManage: boolean }) {
  const links = useApi<{ assets: PageAssetRef[] }>(`/pages/${pageId}/links`);
  const [editing, setEditing] = useState(false);
  return (
    <Card
      title="Assets this page is about"
      actions={
        canManage && (
          <Button size="sm" icon={<Link2 className="size-3.5" aria-hidden />} onClick={() => setEditing(true)}>
            Change
          </Button>
        )
      }
    >
      {links.isPending ? (
        <Spinner />
      ) : links.isError ? (
        <ErrorState error={links.error} onRetry={() => void links.refetch()} compact />
      ) : links.data.assets.length === 0 ? (
        <EmptyState compact title="No assets linked">
          Link the switches, servers and other assets this page describes, so that each asset lists it.
        </EmptyState>
      ) : (
        <ul className="flex flex-wrap gap-2 text-sm" aria-label="Linked assets">
          {links.data.assets.map((a) => (
            <li key={a.id} className="rounded-full border border-line px-2.5 py-0.5">
              {a.name || "Unnamed asset"} <span className="text-xs text-muted">{a.kind.replace(/_/g, " ")}</span>
            </li>
          ))}
        </ul>
      )}
      {editing && links.data && <LinksDialog pageId={pageId} organizationId={organizationId} current={links.data.assets} onClose={() => setEditing(false)} />}
    </Card>
  );
}

function LinksDialog({ pageId, organizationId, current, onClose }: { pageId: string; organizationId: string; current: PageAssetRef[]; onClose: () => void }) {
  const toast = useToast();
  const assets = useApi<{ items: Asset[] }>(`/organizations/${organizationId}/assets`, { limit: 200 }, { staleTime: 30_000 });
  const [chosen, setChosen] = useState<Set<string>>(() => new Set(current.map((a) => a.id)));
  const [filter, setFilter] = useState("");
  useEffect(() => setChosen(new Set(current.map((a) => a.id))), [current]);
  const save = useApiMutation((ids: string[]) => api.put(`/pages/${pageId}/links`, { assets: ids }), {
    invalidate: [`/pages/${pageId}/links`, "/audit", "/assets"],
    onSuccess: () => {
      toast.success("The links were saved.");
      onClose();
    },
  });
  const q = filter.trim().toLowerCase();
  // What is linked and not in the first 200 stays listed, so that it can be unlinked.
  const known = new Map<string, string>(current.map((a) => [a.id, a.name]));
  for (const a of assets.data?.items ?? []) known.set(a.id, a.name);
  const rows = [...known].filter(([, name]) => q === "" || name.toLowerCase().includes(q)).sort((a, b) => a[1].localeCompare(b[1]));
  const toggle = (id: string, on: boolean) =>
    setChosen((s) => {
      const next = new Set(s);
      if (on) next.add(id);
      else next.delete(id);
      return next;
    });
  return (
    <Dialog
      open
      onClose={onClose}
      title="Assets this page is about"
      description={`Choose up to ${MAX_LINKS}. Each of them lists this page.`}
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" loading={save.isPending} disabled={chosen.size > MAX_LINKS} onClick={() => save.mutate([...chosen])}>
            Save links
          </Button>
        </>
      }
    >
      <TextField label="Find an asset" value={filter} onChange={(e) => setFilter(e.target.value)} />
      {assets.isPending ? (
        <Spinner />
      ) : assets.isError ? (
        <ErrorState error={assets.error} onRetry={() => void assets.refetch()} compact />
      ) : (
        <ul aria-label="Assets" className="mt-2 max-h-64 overflow-auto rounded border border-line p-2 text-sm">
          {rows.length === 0 && <li className="text-muted">No asset matches.</li>}
          {rows.map(([id, name]) => (
            <li key={id}>
              <label className="flex items-center gap-2 py-0.5">
                <input type="checkbox" checked={chosen.has(id)} onChange={(e) => toggle(id, e.target.checked)} /> {name || "Unnamed asset"}
              </label>
            </li>
          ))}
        </ul>
      )}
      {chosen.size > MAX_LINKS && <p className="mt-2 text-sm text-danger">A page links to at most {MAX_LINKS} assets.</p>}
      <p className="mt-2 text-xs text-muted">{chosen.size} chosen.</p>
      <InlineError error={save.error} />
    </Dialog>
  );
}

/** The card on an asset: the pages that link to it, each opening on its organization's Documentation tab. */
export function AssetPages({ assetId, organizationId }: { assetId: string; organizationId: string }) {
  const pages = useApi<{ items: DocPage[] }>(`/assets/${assetId}/pages`);
  if (pages.isPending || (pages.data && pages.data.items.length === 0)) return null;
  if (pages.isError) return null;
  return (
    <Card title="Pages about this asset" className="mt-4">
      <ul className="flex flex-col gap-1 text-sm" aria-label="Pages about this asset">
        {pages.data.items.map((p) => (
          <li key={p.id}>
            <Link className="text-accent hover:underline" to={`/organizations/${organizationId}?tab=documentation&page=${p.id}`}>
              {p.title}
            </Link>
            {p.section && <span className="text-xs text-muted"> · {p.section}</span>}
          </li>
        ))}
      </ul>
    </Card>
  );
}
