// The page editor (ADR-0066, "Pages"): a text area with a toolbar that inserts Markdown, and a preview. There is no
// autosave and no draft kept in the browser; a person who leaves with unsaved changes is asked first. A save names the
// version it was made from: if the page has moved on, both texts are shown and nothing is merged for the person.

import { useEffect, useId, useMemo, useRef, useState, type FormEvent } from "react";
import { Bold, Code, Heading2, Italic, Link2, List, ListChecks, Quote, Table } from "lucide-react";
import { ApiError, api, request } from "../../api/client";
import type { DocPage, PageFormat, PageSubject } from "../../api/pageTypes";
import { Dialog } from "../../components/Dialog";
import { Alert, Button, Field, IconButton, InlineError, Segmented, SelectField, Textarea, TextField } from "../../components/ui";
import { referencesHref } from "./SecretWarning";
import { Markdown } from "./Markdown";

export const MAX_BODY_BYTES = 256 * 1024;

const TOOLS: { label: string; icon: typeof Bold; before: string; after: string; fill: string; line?: boolean }[] = [
  { label: "Heading", icon: Heading2, before: "## ", after: "", fill: "Heading", line: true },
  { label: "Bold", icon: Bold, before: "**", after: "**", fill: "bold text" },
  { label: "Italic", icon: Italic, before: "_", after: "_", fill: "italic text" },
  { label: "Link", icon: Link2, before: "[", after: "](https://)", fill: "link text" },
  { label: "Bulleted list", icon: List, before: "- ", after: "", fill: "item", line: true },
  { label: "Task list", icon: ListChecks, before: "- [ ] ", after: "", fill: "task", line: true },
  { label: "Quote", icon: Quote, before: "> ", after: "", fill: "quote", line: true },
  { label: "Code", icon: Code, before: "`", after: "`", fill: "code" },
  { label: "Table", icon: Table, before: "| Name | Value |\n| --- | --- |\n| ", after: " |  |", fill: "item", line: true },
];

const byteLength = (s: string) => new TextEncoder().encode(s).length;

/** The editor for a new page (page null) or an existing one. */
export function PageEditor({ page, subject, subjectId, onClose, onSaved }: { page: DocPage | null; subject: PageSubject; subjectId: string; onClose: () => void; onSaved: (p: DocPage) => void }) {
  const area = useRef<HTMLTextAreaElement>(null);
  const textId = useId();
  const [base, setBase] = useState(page);
  const [title, setTitle] = useState(page?.title ?? "");
  const [section, setSection] = useState(page?.section ?? "");
  const [format, setFormat] = useState<PageFormat>(page?.format ?? "markdown");
  const [body, setBody] = useState(page?.body ?? "");
  const [pinned, setPinned] = useState(page?.pinned ?? false);
  const [restricted, setRestricted] = useState(page?.restricted ?? false);
  const [note, setNote] = useState("");
  const [mode, setMode] = useState<"write" | "preview">("write");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<unknown>(null);
  const [warn, setWarn] = useState<number[] | null>(null);
  const [theirs, setTheirs] = useState<DocPage | null>(null);
  const [leaving, setLeaving] = useState(false);

  const changed = useMemo(
    () => (base ? title !== base.title || format !== base.format || body !== (base.body ?? "") || section !== base.section || pinned !== base.pinned || restricted !== base.restricted : title !== "" || body !== ""),
    [base, title, format, body, section, pinned, restricted],
  );
  // Leaving the page with changes asks first; nothing is kept in the browser.
  useEffect(() => {
    if (!changed) return;
    const warnUnload = (e: BeforeUnloadEvent) => e.preventDefault();
    window.addEventListener("beforeunload", warnUnload);
    return () => window.removeEventListener("beforeunload", warnUnload);
  }, [changed]);

  const tooBig = byteLength(body) > MAX_BODY_BYTES;
  const insert = (t: (typeof TOOLS)[number]) => {
    const el = area.current;
    const start = el?.selectionStart ?? body.length;
    const end = el?.selectionEnd ?? body.length;
    const chosen = body.slice(start, end) || t.fill;
    const lead = t.line && start > 0 && body[start - 1] !== "\n" ? "\n" : "";
    const next = body.slice(0, start) + lead + t.before + chosen + t.after + body.slice(end);
    setBody(next);
    requestAnimationFrame(() => {
      el?.focus();
      const from = start + lead.length + t.before.length;
      el?.setSelectionRange(from, from + chosen.length);
    });
  };

  const save = async (acknowledge: boolean, from?: DocPage) => {
    setSaving(true);
    setError(null);
    const cur = from ?? base;
    try {
      let saved: DocPage;
      if (!cur) {
        saved = await request<DocPage>("POST", "/pages", { params: { subject: `${subject}:${subjectId}` }, body: { title, format, body, section, pinned, restricted, note, acknowledgeSecrets: acknowledge } });
      } else {
        const patch: Record<string, unknown> = { note, acknowledgeSecrets: acknowledge };
        if (title !== cur.title) patch.title = title;
        if (format !== cur.format) patch.format = format;
        if (body !== (cur.body ?? "")) patch.body = body;
        if (section !== cur.section) patch.section = section;
        if (pinned !== cur.pinned) patch.pinned = pinned;
        if (restricted !== cur.restricted) patch.restricted = restricted;
        if (patch.title !== undefined || patch.format !== undefined || patch.body !== undefined) patch.baseVersion = cur.version;
        saved = await api.patch<DocPage>(`/pages/${cur.id}`, patch);
      }
      setWarn(null);
      setBase(saved);
      setNote("");
      onSaved(saved);
    } catch (e) {
      if (e instanceof ApiError && e.code === "secret_like_text") setWarn(e.lines);
      else if (e instanceof ApiError && e.code === "page_changed" && cur) {
        try {
          setTheirs(await api.get<DocPage>(`/pages/${cur.id}`));
        } catch (e2) {
          setError(e2);
        }
        setError(e);
      } else setError(e);
    } finally {
      setSaving(false);
    }
  };
  const submit = (e: FormEvent) => {
    e.preventDefault();
    void save(false);
  };
  const close = () => (changed ? setLeaving(true) : onClose());
  const lines = body.split("\n");
  // Opened in a new tab, so that the unsaved text stays. A device's page has no tab of its own for it.
  const refHref = page ? referencesHref(page.siteId ? "site" : "organization", page.siteId ?? page.organizationId) : subject === "device" ? undefined : referencesHref(subject, subjectId);

  return (
    <form onSubmit={submit} className="flex flex-col gap-3" aria-label={page ? "Edit page" : "New page"}>
      <div className="grid grid-cols-1 gap-3 md:grid-cols-3">
        <TextField label="Title" value={title} onChange={(e) => setTitle(e.target.value)} maxLength={200} required className="md:col-span-2" />
        <TextField label="Section" hint="Groups pages in the list." value={section} onChange={(e) => setSection(e.target.value)} maxLength={100} />
      </div>
      <div className="flex flex-wrap items-end gap-3">
        <SelectField label="Format" value={format} onChange={(e) => setFormat(e.target.value as PageFormat)}>
          <option value="markdown">Markdown</option>
          <option value="text">Plain text</option>
        </SelectField>
        <label className="flex items-center gap-2 pb-2 text-sm">
          <input type="checkbox" checked={pinned} onChange={(e) => setPinned(e.target.checked)} /> Pin to the top
        </label>
        {(page?.canRestrict || (!page && subject !== "device") || restricted) && (
          <label className="flex items-center gap-2 pb-2 text-sm">
            <input type="checkbox" checked={restricted} disabled={page ? !page.canRestrict : false} onChange={(e) => setRestricted(e.target.checked)} /> Restricted: only Site Administrators and above can see it
          </label>
        )}
        <Segmented<"write" | "preview"> label="Editor mode" value={mode} onChange={setMode} options={[{ value: "write", label: "Write" }, { value: "preview", label: "Preview" }]} className="ml-auto" />
      </div>
      {mode === "write" ? (
        <>
          {format === "markdown" && (
            <div className="flex flex-wrap gap-1" role="toolbar" aria-label="Insert Markdown">
              {TOOLS.map((t) => (
                <IconButton key={t.label} label={t.label} type="button" onClick={() => insert(t)}>
                  <t.icon className="size-4" aria-hidden />
                </IconButton>
              ))}
            </div>
          )}
          <Field label="Text" htmlFor={textId} hint={tooBig ? undefined : `${Math.round(byteLength(body) / 1024)} KiB of 256`} error={tooBig ? "A page holds at most 256 KiB of text." : undefined}>
            <Textarea ref={area} id={textId} value={body} onChange={(e) => setBody(e.target.value)} rows={16} className="font-mono" spellCheck aria-invalid={tooBig || undefined} />
          </Field>
        </>
      ) : (
        <div className="min-h-40 rounded border border-line p-3" aria-label="Preview">
          {format === "markdown" ? <Markdown source={body} /> : <pre className="whitespace-pre-wrap break-words text-sm">{body}</pre>}
        </div>
      )}
      <TextField label="What changed" hint="Optional, kept with this version." value={note} onChange={(e) => setNote(e.target.value)} maxLength={500} />
      <InlineError error={error instanceof ApiError && error.code === "page_changed" ? null : error} fields={["title", "format", "body", "section", "note"]} />
      <div className="flex flex-wrap gap-2">
        <Button type="submit" variant="primary" loading={saving} disabled={!changed || tooBig || title.trim() === ""}>
          Save
        </Button>
        <Button type="button" onClick={close}>
          Cancel
        </Button>
      </div>

      <Dialog
        open={warn !== null}
        onClose={() => setWarn(null)}
        title="This looks like a password or a key"
        description="Pages are read by many people and kept in history. A secret belongs in a credential, where it is sealed and every read is recorded."
        footer={
          <>
            <Button onClick={() => setWarn(null)}>Go back and edit</Button>
            <Button variant="danger" loading={saving} onClick={() => void save(true)}>
              Save anyway
            </Button>
          </>
        }
      >
        <ul aria-label="Lines that look like secrets" className="max-h-60 overflow-auto rounded border border-line p-2 font-mono text-xs">
          {(warn ?? []).map((n) => (
            <li key={n}>
              Line {n}: {lines[n - 1] ?? ""}
            </li>
          ))}
        </ul>
        <p className="mt-2 text-sm text-muted">
          Store it in a credential, or note where it is kept in a password manager reference, both on the Credentials tab. Then remove it from the page. Lines saved anyway are never searched.
        </p>
        {refHref && (
          <p className="mt-2 text-sm">
            <a href={refHref} target="_blank" rel="noopener noreferrer" className="text-accent underline">
              Add a password manager reference instead
            </a>
          </p>
        )}
      </Dialog>

      <Dialog
        open={theirs !== null}
        onClose={() => setTheirs(null)}
        size="lg"
        title="Someone saved this page after you opened it"
        description={`${theirs?.updatedBy || "Someone"} saved a newer version. Nothing was merged. Copy what you need from their text into yours, then save again.`}
        footer={
          <>
            <Button
              onClick={() => {
                if (!theirs) return;
                // Their text becomes the base; yours stays in the editor to merge by hand.
                setBase(theirs);
                setTheirs(null);
                setError(null);
              }}
            >
              Keep editing mine on their version
            </Button>
            <Button
              variant="danger"
              onClick={() => {
                if (!theirs) return;
                setTitle(theirs.title);
                setFormat(theirs.format);
                setBody(theirs.body ?? "");
                setBase(theirs);
                setTheirs(null);
                setError(null);
              }}
            >
              Discard mine, use theirs
            </Button>
          </>
        }
      >
        <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
          <div>
            <h3 className="mb-1 text-sm font-medium">Their version</h3>
            <pre aria-label="Their version" className="max-h-72 overflow-auto whitespace-pre-wrap rounded border border-line p-2 text-xs">{theirs?.body}</pre>
          </div>
          <div>
            <h3 className="mb-1 text-sm font-medium">Your version</h3>
            <pre aria-label="Your version" className="max-h-72 overflow-auto whitespace-pre-wrap rounded border border-line p-2 text-xs">{body}</pre>
          </div>
        </div>
      </Dialog>

      <Dialog
        open={leaving}
        onClose={() => setLeaving(false)}
        title="Leave without saving?"
        description="Your changes are not saved anywhere else."
        size="sm"
        footer={
          <>
            <Button onClick={() => setLeaving(false)}>Keep editing</Button>
            <Button variant="danger" onClick={onClose}>
              Discard changes
            </Button>
          </>
        }
      />
      {error instanceof ApiError && error.code === "page_changed" && <Alert tone="warn">{error.message}</Alert>}
    </form>
  );
}
