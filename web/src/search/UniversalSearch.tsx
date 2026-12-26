// The search in the top bar (ADR-0141): one box over every kind of record, opened from any page with Ctrl+K, Cmd+K
// or "/". Opening it reads nothing but what is typed.

import { useEffect, useId, useRef, useState, type KeyboardEvent as ReactKeyboardEvent } from "react";
import { useLocation, useNavigate } from "react-router";
import { AppWindow, Bell, Building2, Contact, FileCode2, Folder, KeyRound, ListChecks, MapPin, Monitor, Package, Search, StickyNote, TextCursorInput, UserCircle, type LucideIcon } from "lucide-react";
import { useApi } from "../api/hooks";
import { useAuth } from "../auth/AuthContext";
import { Dialog } from "../components/Dialog";
import { isTyping } from "../components/Filters";
import { cx, ErrorState, Input, Spinner } from "../components/ui";
import { useDebounced } from "../nav/useDebounced";
import { appPages } from "./appPages";
import { recent, remember } from "./recent";
import { contextOf, targetOf, type Item, type Kind } from "./targets";

const KINDS: Record<Kind, [group: string, icon: LucideIcon]> = {
  app: ["Pages and settings", AppWindow],
  device: ["Devices", Monitor],
  organization: ["Organizations", Building2],
  site: ["Sites", MapPin],
  group: ["Device groups", Folder],
  script: ["Scripts", FileCode2],
  job: ["Jobs", ListChecks],
  alert: ["Alerts", Bell],
  page: ["Documentation pages", StickyNote],
  credential: ["Credentials", KeyRound],
  reference: ["Password manager references", KeyRound],
  contact: ["Contacts", Contact],
  asset: ["Assets", Package],
  field: ["Custom fields", TextCursorInput],
  user: ["Users", UserCircle],
};

interface Found {
  groups: { kind: Kind; items: Item[]; more: number; capped: boolean }[];
  organization: { id: string; name: string } | null;
}

interface Section {
  key: string;
  label: string;
  items: Item[];
  count?: string;
  more?: number;
}

export function UniversalSearch() {
  const [open, setOpen] = useState(false);
  useEffect(() => {
    function onKey(e: KeyboardEvent) {
      const chord = (e.ctrlKey || e.metaKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "k";
      const slash = e.key === "/" && !e.ctrlKey && !e.metaKey && !e.altKey && !isTyping(e.target);
      if ((!chord && !slash) || e.defaultPrevented) return;
      // A terminal keeps its own Ctrl+K, and another dialog keeps the page.
      if ((e.target instanceof Element && e.target.closest(".xterm")) || document.querySelector("dialog[open]")) return;
      e.preventDefault();
      setOpen(true);
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);
  return (
    <>
      <button
        type="button"
        onClick={() => setOpen(true)}
        aria-label="Search everything"
        aria-keyshortcuts="Control+K Meta+K /"
        className="inline-flex h-8 items-center gap-2 rounded-md border border-line bg-raised px-2.5 text-sm text-muted hover:bg-hover hover:text-fg sm:w-72"
      >
        <Search className="size-4 shrink-0" aria-hidden />
        <span className="hidden flex-1 text-left sm:inline">Search</span>
        <kbd className="hidden rounded border border-line px-1 text-xs sm:inline">Ctrl K</kbd>
      </button>
      <Dialog open={open} onClose={() => setOpen(false)} title="Search" size="lg">
        <Palette onClose={() => setOpen(false)} />
      </Dialog>
    </>
  );
}

function Palette({ onClose }: { onClose: () => void }) {
  const { session, can, canAt, isSuperAdmin } = useAuth();
  const location = useLocation();
  const navigate = useNavigate();
  const userId = session?.user.id ?? "";
  const [text, setText] = useState("");
  const [only, setOnly] = useState(false);
  const [at, setAt] = useState(0);
  const [kept] = useState(() => recent(userId));
  const input = useRef<HTMLInputElement>(null);
  const id = useId();

  const typed = text.trim();
  const asked = useDebounced(typed, 200);
  const searching = typed.length >= 2;
  const context = contextOf(location.pathname, location.search);
  const found = useApi<Found>(searching && asked.length >= 2 ? "/search/all" : null, { q: asked, ...context, only: only ? "true" : undefined }, { staleTime: 10_000, keepPrevious: true });
  const data = searching ? found.data : undefined;
  const waiting = searching && (asked !== typed || found.isFetching);

  // The dialog is shown after this mounts, and showing it moves the focus.
  useEffect(() => {
    const t = setTimeout(() => input.current?.focus(), 0);
    return () => clearTimeout(t);
  }, []);
  useEffect(() => setAt(0), [typed, only]);

  const pages = searching ? appPages(typed, can, isSuperAdmin) : [];
  const sections: Section[] = !searching
    ? kept.length > 0
      ? [{ key: "recent", label: "Recently opened", items: kept }]
      : []
    : [
        ...(pages.length > 0 ? [{ key: "app", label: KINDS.app[0], items: pages.slice(0, 8), count: String(pages.length) }] : []),
        ...(data?.groups ?? []).map((g) => ({ key: g.kind, label: KINDS[g.kind][0], items: g.items, more: g.more, count: `${g.items.length + g.more}${g.capped ? "+" : ""}` })),
      ];
  const items = sections.flatMap((s) => s.items);
  const current = Math.min(at, items.length - 1);
  const optionId = (n: number) => `${id}-${n}`;

  useEffect(() => {
    document.getElementById(`${id}-${current}`)?.scrollIntoView({ block: "nearest" });
  }, [id, current]);

  function go(item: Item) {
    remember(userId, item);
    onClose();
    navigate(targetOf(item, (organizationId) => canAt("doc.view", { organizationId })));
  }

  function onKeyDown(e: ReactKeyboardEvent) {
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      if (items.length > 0) setAt((current + (e.key === "ArrowDown" ? 1 : items.length - 1)) % items.length);
    } else if (e.key === "Enter") {
      e.preventDefault();
      // Results still on their way are for what was typed before.
      const item = items[current];
      if (item && !(waiting && item.kind !== "app")) go(item);
    } else if (e.key === "Escape") {
      // A search field would only empty itself.
      e.preventDefault();
      onClose();
    }
  }

  let n = -1;
  return (
    <div className="flex flex-col gap-3">
      <Input
        ref={input}
        type="search"
        role="combobox"
        aria-label="Search everything"
        aria-expanded={items.length > 0}
        aria-controls={`${id}-list`}
        aria-activedescendant={current >= 0 ? optionId(current) : undefined}
        placeholder="Devices, people, scripts, documentation, settings…"
        maxLength={200}
        autoComplete="off"
        value={text}
        onChange={(e) => setText(e.target.value)}
        onKeyDown={onKeyDown}
      />
      {data?.organization && (
        <label className="flex items-center gap-2 text-sm text-muted">
          <input type="checkbox" checked={only} onChange={(e) => setOnly(e.target.checked)} />
          This organization only ({data.organization.name})
        </label>
      )}
      {searching && found.isError && <ErrorState error={found.error} compact />}
      {waiting && <Spinner />}
      <div id={`${id}-list`} role="listbox" aria-label="Results" className="flex flex-col gap-3">
        {sections.map((s) => (
          <div key={s.key} role="group" aria-label={s.count ? `${s.label} (${s.count})` : s.label}>
            <div className="px-2 pb-1 text-xs font-medium tracking-wide text-muted uppercase" aria-hidden>
              {s.label}
              {s.count && <span className="ml-1.5 tabular-nums">{s.count}</span>}
            </div>
            {s.items.map((item) => {
              const i = ++n;
              const Icon = KINDS[item.kind]?.[1] ?? Search;
              const where = [item.organizationName, item.siteName].filter((x) => x && x !== item.name).join(" / ");
              return (
                <div
                  key={`${item.kind}-${item.id}`}
                  id={optionId(i)}
                  role="option"
                  aria-selected={i === current}
                  onMouseMove={() => setAt(i)}
                  onClick={() => go(item)}
                  className={cx("flex cursor-pointer items-center gap-2.5 rounded-md px-2 py-1.5", i === current && "bg-hover")}
                >
                  <Icon className="size-4 shrink-0 text-muted" aria-hidden />
                  <span className="min-w-0 flex-1">
                    <span className="block truncate text-sm font-medium">{item.name}</span>
                    {item.detail && <span className="block truncate text-xs text-muted">{item.detail}</span>}
                  </span>
                  {where && <span className="max-w-[45%] truncate text-xs text-subtle">{where}</span>}
                </div>
              );
            })}
            {!!s.more && <p className="px-2 py-1 text-xs text-muted">{s.more} more. Type more to narrow the search.</p>}
          </div>
        ))}
      </div>
      {!searching && kept.length === 0 && <p className="text-sm text-muted">Type at least two characters.</p>}
      {searching && !waiting && !found.isError && items.length === 0 && <p className="text-sm text-muted">Nothing found.</p>}
    </div>
  );
}
