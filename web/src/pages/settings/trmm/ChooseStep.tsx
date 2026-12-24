import { useEffect, useId, useRef, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { pathKey } from "../../../api/hooks";
import { Alert, Button, Card, EmptyState, Spinner } from "../../../components/ui";
import { formatDateTime, plural } from "../../../lib/format";
import { BASE, keyed, type SiteComputer, type TrmmImport, type Visible } from "./api";
import { CallError, dropRefused, KeyPrompt, useCall, type HeldKey } from "./shared";

export function ChooseStep({ imp, apiKey, visible, onVisible, onSaved }: {
  imp: TrmmImport;
  apiKey: HeldKey;
  visible: Visible | null;
  onVisible: (v: Visible) => void;
  onSaved: () => void;
}) {
  const load = useCall<Visible>();
  const asked = useRef("");
  const key = apiKey.value;
  const { run } = load;

  const read = (k: string) => run(() => keyed<Visible>("GET", `/${imp.id}/visible`, k)).then((v) => v && onVisible(v));

  // The list reads itself once for each key entered.
  useEffect(() => {
    if (visible || !key || asked.current === key) return;
    asked.current = key;
    void read(key);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [visible, key]);
  useEffect(() => {
    if (!load.error) return;
    asked.current = "";
    dropRefused(load.error, apiKey);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [load.error]);

  if (!visible) {
    if (!key) return <KeyPrompt why="The key is needed to list the clients and sites it can see." onKey={apiKey.set} error={load.error} />;
    if (load.error) {
      return (
        <div className="flex flex-col items-start gap-3">
          <CallError error={load.error} />
          <Button onClick={() => void read(key)}>Try again</Button>
        </div>
      );
    }
    return <Spinner label="Reading TacticalRMM…" />;
  }
  return <SiteList imp={imp} apiKey={apiKey} visible={visible} onSaved={onSaved} />;
}

/** What is ticked: whole sites, and single computers by site ID. A site is never both. */
interface Ticked {
  whole: Set<number>;
  picks: Record<number, string[]>;
}

function initialTicks(imp: TrmmImport, visible: Visible): Ticked {
  const seen = new Set(visible.clients.flatMap((c) => c.sites).map((s) => s.id));
  const kept = imp.sites.filter((s) => seen.has(s.id));
  return {
    whole: new Set(kept.filter((s) => !s.agents?.length).map((s) => s.id)),
    picks: Object.fromEntries(kept.flatMap((s) => (s.agents?.length ? [[s.id, s.agents]] : []))),
  };
}

function SiteList({ imp, apiKey, visible, onSaved }: { imp: TrmmImport; apiKey: HeldKey; visible: Visible; onSaved: () => void }) {
  const client = useQueryClient();
  const [ticked, setTicked] = useState(() => initialTicks(imp, visible));
  const [wanted, setWanted] = useState(false);
  const save = useCall<TrmmImport>();
  const computers = Object.values(ticked.picks).reduce((n, list) => n + list.length, 0);
  const nothing = ticked.whole.size === 0 && computers === 0;

  async function send(key: string) {
    const body = { siteIds: [...ticked.whole], ...(computers > 0 && { computers: ticked.picks }) };
    const saved = await save.run(() => keyed<TrmmImport>("PUT", `/${imp.id}/sites`, key, body));
    if (!saved) return;
    await client.invalidateQueries({ queryKey: pathKey(BASE) });
    onSaved();
  }
  function submit() {
    if (apiKey.value) void send(apiKey.value);
    else setWanted(true);
  }
  useEffect(() => {
    if (save.error) dropRefused(save.error, apiKey);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [save.error]);

  /** Ticks or unticks sites whole, which drops the computers picked under them. */
  function toggle(ids: number[], on: boolean) {
    const whole = new Set(ticked.whole);
    const picks = { ...ticked.picks };
    for (const id of ids) {
      delete picks[id];
      if (on) whole.add(id);
      else whole.delete(id);
    }
    setTicked({ whole, picks });
  }
  function pick(site: number, agent: string, on: boolean) {
    const list = (ticked.picks[site] ?? []).filter((a) => a !== agent);
    if (on) list.push(agent);
    const picks = { ...ticked.picks };
    if (list.length > 0) picks[site] = list;
    else delete picks[site];
    setTicked({ whole: ticked.whole, picks });
  }

  return (
    <div className="flex flex-col gap-5">
      <Alert tone="warn" title="Check what this key can see">
        {visible.notice}
      </Alert>
      <Card title="Sites to import">
        {visible.clients.length === 0 ? (
          <EmptyState title="This key sees no clients" compact />
        ) : (
          <ul className="space-y-4">
            {visible.clients.map((c) => {
              const ids = c.sites.map((s) => s.id);
              const whole = ids.filter((id) => ticked.whole.has(id)).length;
              const some = ids.some((id) => ticked.whole.has(id) || ticked.picks[id]);
              return (
                <li key={c.id}>
                  <label className="flex items-center gap-2 text-sm font-medium">
                    <input
                      type="checkbox"
                      checked={ids.length > 0 && whole === ids.length}
                      ref={(el) => {
                        if (el) el.indeterminate = some && whole < ids.length;
                      }}
                      disabled={ids.length === 0}
                      onChange={(e) => toggle(ids, e.target.checked)}
                    />
                    {c.name}
                    <span className="font-normal text-muted">{plural(c.computers, "computer")}</span>
                  </label>
                  <ul className="mt-1.5 ml-6 space-y-1.5">
                    {c.sites.map((s) => (
                      <SiteRow
                        key={s.id}
                        imp={imp}
                        apiKey={apiKey}
                        site={s}
                        whole={ticked.whole.has(s.id)}
                        picked={ticked.picks[s.id] ?? []}
                        onWhole={(on) => toggle([s.id], on)}
                        onPick={(agent, on) => pick(s.id, agent, on)}
                      />
                    ))}
                  </ul>
                </li>
              );
            })}
          </ul>
        )}
      </Card>
      {wanted && !apiKey.value && (
        <KeyPrompt
          why="The key is needed to save the sites."
          onKey={(k) => {
            apiKey.set(k);
            setWanted(false);
            void send(k);
          }}
        />
      )}
      <CallError error={save.error} />
      <div className="flex items-center gap-3">
        <Button variant="primary" onClick={submit} loading={save.pending} disabled={nothing}>
          Save and preview
        </Button>
        <span className="text-sm text-muted">{tickedText(ticked.whole.size, computers)} EasyRMM uses only these.</span>
      </div>
    </div>
  );
}

function tickedText(sites: number, computers: number): string {
  if (computers === 0) return `${plural(sites, "site")} ticked.`;
  if (sites === 0) return `${plural(computers, "computer")} ticked.`;
  return `${plural(sites, "whole site")} and ${plural(computers, "computer")} ticked.`;
}

function SiteRow({ imp, apiKey, site, whole, picked, onWhole, onPick }: {
  imp: TrmmImport;
  apiKey: HeldKey;
  site: Visible["clients"][number]["sites"][number];
  whole: boolean;
  picked: string[];
  onWhole: (on: boolean) => void;
  onPick: (agent: string, on: boolean) => void;
}) {
  const [open, setOpen] = useState(false);
  // Once opened the list stays mounted, so closing it does not read TRMM again.
  const [opened, setOpened] = useState(false);
  const listId = useId();
  return (
    <li>
      <div className="flex flex-wrap items-center gap-2">
        <label className="flex items-center gap-2 text-sm">
          <input
            type="checkbox"
            checked={whole}
            ref={(el) => {
              if (el) el.indeterminate = !whole && picked.length > 0;
            }}
            onChange={(e) => onWhole(e.target.checked)}
          />
          {site.name}
          <span className="text-muted">{plural(site.computers, "computer")}</span>
        </label>
        <Button
          size="sm"
          aria-expanded={open}
          aria-controls={listId}
          aria-label={`Show computers in ${site.name}`}
          onClick={() => {
            setOpen(!open);
            setOpened(true);
          }}
        >
          {open ? "Hide computers" : "Show computers"}
        </Button>
      </div>
      <div id={listId} hidden={!open} className="mt-1.5 ml-6">
        {opened && <Computers imp={imp} apiKey={apiKey} site={site} whole={whole} picked={picked} onPick={onPick} />}
      </div>
    </li>
  );
}

const STATUS: Record<string, string> = { online: "Online", offline: "Offline", overdue: "Overdue" };

function Computers({ imp, apiKey, site, whole, picked, onPick }: {
  imp: TrmmImport;
  apiKey: HeldKey;
  site: { id: number; name: string };
  whole: boolean;
  picked: string[];
  onPick: (agent: string, on: boolean) => void;
}) {
  const load = useCall<{ computers: SiteComputer[] }>();
  const asked = useRef("");
  const key = apiKey.value;
  const { run } = load;
  const read = (k: string) => run(() => keyed<{ computers: SiteComputer[] }>("GET", `/${imp.id}/sites/${site.id}/computers`, k));

  // The list reads itself once for each key entered.
  useEffect(() => {
    if (load.data || !key || asked.current === key) return;
    asked.current = key;
    void read(key);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [load.data, key]);
  useEffect(() => {
    if (!load.error) return;
    asked.current = "";
    dropRefused(load.error, apiKey);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [load.error]);

  if (!load.data) {
    if (!key) return <KeyPrompt why={`The key is needed to list the computers of ${site.name}.`} onKey={apiKey.set} error={load.error} />;
    if (load.error) {
      return (
        <div className="flex flex-col items-start gap-2">
          <CallError error={load.error} />
          <Button size="sm" onClick={() => void read(key)}>
            Try again
          </Button>
        </div>
      );
    }
    return <Spinner label="Reading TacticalRMM…" />;
  }
  const list = load.data.computers;
  // Picked before, and no longer in TRMM's list: shown, so it can be unticked.
  const gone = picked.filter((a) => !list.some((c) => c.agentId === a));
  return (
    <div className="space-y-1.5">
      {whole && <p className="text-sm text-muted">The whole site goes to one EasyRMM site. Untick the site to pick single computers.</p>}
      {list.length === 0 && gone.length === 0 && <p className="text-sm text-muted">This site has no computers.</p>}
      <ul aria-label={`Computers in ${site.name}`} className="space-y-1">
        {list.map((c) => (
          <li key={c.agentId}>
            <label className="flex flex-wrap items-center gap-2 text-sm">
              <input type="checkbox" checked={whole || picked.includes(c.agentId)} disabled={whole} onChange={(e) => onPick(c.agentId, e.target.checked)} />
              {c.hostname}
              <span className="text-muted">
                {[c.operatingSystem, STATUS[c.status] ?? c.status, c.lastSeen && `last seen ${formatDateTime(c.lastSeen)}`].filter(Boolean).join(" · ")}
              </span>
            </label>
          </li>
        ))}
        {gone.map((a) => (
          <li key={a}>
            <label className="flex items-center gap-2 text-sm">
              <input type="checkbox" checked onChange={(e) => onPick(a, e.target.checked)} />
              <span className="text-muted">A computer picked before that TacticalRMM no longer lists ({a})</span>
            </label>
          </li>
        ))}
      </ul>
    </div>
  );
}
