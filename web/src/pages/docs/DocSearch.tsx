// Searching a customer's documentation (ADR-0066, "Search"): pages, custom field values, credentials and password manager references (the last two by name).
// Each word is a prefix of at least three letters. An excerpt marks its matches with two control characters that no
// stored text holds; they are split here into text nodes, and nothing in an excerpt is ever parsed as markup.

import { useState, type FormEvent } from "react";
import { Link } from "react-router";
import { KeyRound, Search, StickyNote, TextCursorInput } from "lucide-react";
import { useApi } from "../../api/hooks";
import type { SearchHit } from "../../api/pageTypes";
import { Button, Card, EmptyState, ErrorState, Spinner, TextField } from "../../components/ui";
import { formatDateTime } from "../../lib/format";

const START = "\u0002";
const STOP = "\u0003";

/** An excerpt as text nodes, the matches inside <mark>. */
export function Excerpt({ text }: { text: string }) {
  const parts: { s: string; hit: boolean }[] = [];
  let hit = false;
  let cur = "";
  for (const ch of text) {
    if (ch === START || ch === STOP) {
      if (cur) parts.push({ s: cur, hit });
      cur = "";
      hit = ch === START;
    } else cur += ch;
  }
  if (cur) parts.push({ s: cur, hit });
  return (
    <>
      {parts.map((p, i) => (p.hit ? <mark key={i}>{p.s}</mark> : <span key={i}>{p.s}</span>))}
    </>
  );
}

/** Words as the server reads them: letters and digits, each at least three characters. */
export function searchable(q: string): boolean {
  const words = q.toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean);
  return words.length > 0 && words.length <= 8 && words.every((w) => [...w].length >= 3) && q.length <= 200;
}

function where(h: SearchHit): string {
  const subject = h.subject ?? "";
  const [kind, id] = subject.split(":");
  if (h.kind === "credential" || h.kind === "reference") return h.siteId ? `/sites/${h.siteId}?tab=credentials` : `/organizations/${h.organizationId}?tab=credentials`;
  if (kind === "site" && id) return `/sites/${id}`;
  if (kind === "contact") return `/organizations/${h.organizationId}?tab=contacts`;
  if (kind === "asset") return `/organizations/${h.organizationId}?tab=assets`;
  return `/organizations/${h.organizationId}`;
}

export function DocSearch({ organizationId, siteId, onOpenPage }: { organizationId?: string; siteId?: string; onOpenPage: (pageId: string) => void }) {
  const [text, setText] = useState("");
  const [asked, setAsked] = useState("");
  const valid = searchable(text);
  const found = useApi<{ hits: SearchHit[]; more: boolean }>(asked ? "/search" : null, { q: asked, organizationId, siteId }, { staleTime: 10_000 });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (valid) setAsked(text.trim());
  };
  return (
    <Card title="Search the documentation">
      <form onSubmit={submit} role="search" className="flex flex-wrap items-end gap-2">
        <TextField label="Search" hint={text && !valid ? "Use words of at least three letters." : "Pages, custom field values, credential names and password manager references."} value={text} onChange={(e) => setText(e.target.value)} maxLength={200} className="min-w-64 flex-1" />
        <Button type="submit" variant="primary" icon={<Search className="size-3.5" aria-hidden />} disabled={!valid}>
          Search
        </Button>
      </form>
      {asked && (
        <div className="mt-3">
          {found.isPending ? (
            <Spinner />
          ) : found.isError ? (
            <ErrorState error={found.error} compact />
          ) : found.data.hits.length === 0 ? (
            <EmptyState compact title="Nothing found">
              No page, field, credential or reference has all of those words.
            </EmptyState>
          ) : (
            <ul aria-label="Search results" className="divide-y divide-line rounded border border-line">
              {found.data.hits.map((h) => (
                <li key={`${h.kind}-${h.id}`} className="px-3 py-2">
                  {h.kind === "page" ? (
                    <button type="button" className="flex items-center gap-2 text-left font-medium hover:underline" onClick={() => onOpenPage(h.id)}>
                      <StickyNote className="size-4 text-muted" aria-hidden /> {h.title}
                    </button>
                  ) : (
                    <Link to={where(h)} className="flex items-center gap-2 font-medium hover:underline">
                      {h.kind === "credential" || h.kind === "reference" ? <KeyRound className="size-4 text-muted" aria-hidden /> : <TextCursorInput className="size-4 text-muted" aria-hidden />}
                      {h.kind === "credential" ? `Credential: ${h.title}` : h.kind === "reference" ? `Password manager reference: ${h.title}` : `${h.title}${h.subjectName ? ` of ${h.subjectName}` : ""}`}
                    </Link>
                  )}
                  {h.excerpt && (
                    <p className="mt-0.5 break-words text-sm text-muted">
                      <Excerpt text={h.excerpt} />
                    </p>
                  )}
                  <p className="text-xs text-subtle">
                    {h.section ? `${h.section} · ` : ""}
                    {formatDateTime(h.updatedAt)}
                  </p>
                </li>
              ))}
            </ul>
          )}
          {found.data?.more && <p className="mt-2 text-xs text-muted">There are more results. Add a word to narrow the search.</p>}
        </div>
      )}
    </Card>
  );
}
