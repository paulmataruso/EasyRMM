import { useEffect, useRef, useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { pathKey } from "../../../api/hooks";
import { Alert, Button, Card, EmptyState, Spinner } from "../../../components/ui";
import { plural } from "../../../lib/format";
import { BASE, keyed, type TrmmImport, type Visible } from "./api";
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

function SiteList({ imp, apiKey, visible, onSaved }: { imp: TrmmImport; apiKey: HeldKey; visible: Visible; onSaved: () => void }) {
  const client = useQueryClient();
  const [ticked, setTicked] = useState(() => {
    const kept = new Set(imp.sites.map((s) => s.id));
    return new Set(visible.clients.flatMap((c) => c.sites).filter((s) => s.chosen || kept.has(s.id)).map((s) => s.id));
  });
  const [wanted, setWanted] = useState(false);
  const save = useCall<TrmmImport>();

  async function send(key: string) {
    const saved = await save.run(() => keyed<TrmmImport>("PUT", `/${imp.id}/sites`, key, { siteIds: [...ticked] }));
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

  function toggle(ids: number[], on: boolean) {
    const next = new Set(ticked);
    for (const id of ids) {
      if (on) next.add(id);
      else next.delete(id);
    }
    setTicked(next);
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
              const n = ids.filter((id) => ticked.has(id)).length;
              return (
                <li key={c.id}>
                  <label className="flex items-center gap-2 text-sm font-medium">
                    <input
                      type="checkbox"
                      checked={ids.length > 0 && n === ids.length}
                      ref={(el) => {
                        if (el) el.indeterminate = n > 0 && n < ids.length;
                      }}
                      disabled={ids.length === 0}
                      onChange={(e) => toggle(ids, e.target.checked)}
                    />
                    {c.name}
                    <span className="font-normal text-muted">{plural(c.computers, "computer")}</span>
                  </label>
                  <ul className="mt-1.5 ml-6 space-y-1.5">
                    {c.sites.map((s) => (
                      <li key={s.id}>
                        <label className="flex items-center gap-2 text-sm">
                          <input type="checkbox" checked={ticked.has(s.id)} onChange={(e) => toggle([s.id], e.target.checked)} />
                          {s.name}
                          <span className="text-muted">{plural(s.computers, "computer")}</span>
                        </label>
                      </li>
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
        <Button variant="primary" onClick={submit} loading={save.pending} disabled={ticked.size === 0}>
          Save and preview
        </Button>
        <span className="text-sm text-muted">{plural(ticked.size, "site")} ticked. EasyRMM uses only these.</span>
      </div>
    </div>
  );
}
