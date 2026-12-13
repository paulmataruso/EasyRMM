import { useEffect, useRef, useState, type FormEvent } from "react";
import { api } from "../../api/client";
import { apiUrl } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, Card, ErrorState, InlineError, Spinner, TextField, TextareaField } from "../../components/ui";

/** What the runner shows until the server's branding arrives, and where a field is empty (ADR-0080). */
export const DEFAULT_TITLE = "EasyRMM remote support";
export const DEFAULT_MESSAGE = "A technician is about to help you with this computer.";
export const MAX_TITLE = 60;
export const MAX_MESSAGE = 300;
/** The server refuses a larger file; the page says so before sending it. */
export const MAX_LOGO_BYTES = 2 * 1024 * 1024;

export interface QuickAssistBranding {
  title: string;
  message: string;
  hasLogo: boolean;
  logoSha256?: string;
}

/**
 * Settings: the splash window every Quick Assist user sees (ADR-0080, amended 2026-12-12). One brand for the whole server:
 * a title, a short message and a logo. The preview is the window as the user will see it, with the default where a field is empty.
 * Whoever may change server-wide settings changes it; every change is audited.
 */
export function BrandingCard() {
  const toast = useToast();
  const q = useApi<QuickAssistBranding>("/quickassist/branding");
  const [title, setTitle] = useState("");
  const [message, setMessage] = useState("");
  const [file, setFile] = useState<File | null>(null);
  const [fileError, setFileError] = useState<string | null>(null);
  const [preview, setPreview] = useState<string | null>(null);
  const [confirmReset, setConfirmReset] = useState(false);
  const picker = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (q.data) {
      setTitle(q.data.title);
      setMessage(q.data.message);
    }
  }, [q.data]);
  useEffect(() => {
    if (!file) {
      setPreview(null);
      return;
    }
    const url = URL.createObjectURL(file);
    setPreview(url);
    return () => URL.revokeObjectURL(url);
  }, [file]);

  const save = useApiMutation(
    async () => {
      if (q.data && (title !== q.data.title || message !== q.data.message)) await api.put("/quickassist/branding", { title, message });
      if (file) await api.upload("/quickassist/branding/logo", file);
    },
    {
      invalidate: ["/quickassist/branding"],
      onSuccess: () => {
        setFile(null);
        if (picker.current) picker.current.value = "";
        toast.success("Saved. New sessions show it.");
      },
    },
  );
  const removeLogo = useApiMutation(() => api.del("/quickassist/branding/logo"), {
    invalidate: ["/quickassist/branding"],
    onSuccess: () => toast.success("Logo removed."),
  });
  const reset = useApiMutation(() => api.del("/quickassist/branding"), {
    invalidate: ["/quickassist/branding"],
    onSuccess: () => {
      setConfirmReset(false);
      setFile(null);
      toast.success("The default splash is back.");
    },
  });

  if (q.isPending) return <Spinner />;
  if (q.isError) return <ErrorState error={q.error} onRetry={() => void q.refetch()} />;

  const dirty = title !== q.data.title || message !== q.data.message || file !== null;
  const titleLong = [...title].length > MAX_TITLE;
  const messageLong = [...message].length > MAX_MESSAGE;
  const customised = q.data.title !== "" || q.data.message !== "" || q.data.hasLogo;
  const logoSrc = preview ?? (q.data.hasLogo ? `${apiUrl("/quickassist/branding/logo")}?v=${q.data.logoSha256 ?? ""}` : null);

  function pick(f: File | undefined) {
    setFileError(null);
    if (!f) return setFile(null);
    if (f.type !== "image/png" && f.type !== "image/jpeg") {
      setFile(null);
      return setFileError("Choose a PNG or JPEG picture.");
    }
    if (f.size > MAX_LOGO_BYTES) {
      setFile(null);
      return setFileError("The file is larger than 2 MB.");
    }
    setFile(f);
  }
  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (dirty && !titleLong && !messageLong) save.mutate();
  };

  return (
    <Card title="Quick Assist splash" ariaLabel="Quick Assist splash">
      <form onSubmit={submit} className="grid gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]">
        <div className="space-y-3">
          <p className="text-sm text-muted">
            The window a user sees when they run the Quick Assist program. It is the same for every organization. The program shows
            the default at once and swaps this in once the user has agreed and it has reached the server.
          </p>
          <TextField
            label="Title or company name"
            value={title}
            maxLength={MAX_TITLE + 20}
            onChange={(e) => setTitle(e.target.value)}
            hint={`${[...title].length} of ${MAX_TITLE}. Empty shows "${DEFAULT_TITLE}".`}
            error={titleLong ? `Use at most ${MAX_TITLE} characters.` : undefined}
          />
          <TextareaField
            label="Message"
            rows={3}
            value={message}
            maxLength={MAX_MESSAGE + 50}
            onChange={(e) => setMessage(e.target.value)}
            hint={`${[...message].length} of ${MAX_MESSAGE}. A short line under the title. Empty shows the default.`}
            error={messageLong ? `Use at most ${MAX_MESSAGE} characters.` : undefined}
          />
          <div className="space-y-1.5">
            <label htmlFor="qa-logo" className="text-sm font-medium text-fg">
              Logo
            </label>
            <input
              id="qa-logo"
              ref={picker}
              type="file"
              accept="image/png,image/jpeg"
              onChange={(e) => pick(e.target.files?.[0])}
              className="block w-full text-sm text-muted file:mr-3 file:rounded-md file:border file:border-line file:bg-surface file:px-3 file:py-1.5 file:text-sm file:text-fg"
            />
            <p className="text-xs text-muted">
              PNG or JPEG, up to 2 MB and 4096 by 4096 pixels. The server keeps only the picture, scaled to fit 256 pixels.
            </p>
            {fileError && <p role="alert" className="text-xs text-danger">{fileError}</p>}
            {q.data.hasLogo && !file && (
              <Button variant="ghost" size="sm" onClick={() => removeLogo.mutate()} disabled={removeLogo.isPending}>
                Remove logo
              </Button>
            )}
          </div>
          {(save.error || removeLogo.error) && <InlineError error={save.error ?? removeLogo.error} />}
          <div className="flex flex-wrap gap-2">
            <Button type="submit" disabled={!dirty || titleLong || messageLong || save.isPending}>
              Save splash
            </Button>
            <Button onClick={() => setConfirmReset(true)} disabled={!customised || reset.isPending}>
              Reset to default
            </Button>
          </div>
        </div>
        <div aria-label="Preview of the splash window" className="self-start rounded-lg border border-line bg-white p-4 text-neutral-900 shadow-xs">
          <div className="flex items-start gap-3">
            {logoSrc ? (
              <img src={logoSrc} alt="" className="size-16 shrink-0 object-contain" />
            ) : (
              <div aria-hidden className="grid size-16 shrink-0 place-items-center rounded-xl bg-blue-600 text-3xl font-bold text-white">
                E
              </div>
            )}
            <div className="min-w-0">
              <div data-testid="preview-title" className="truncate text-lg font-semibold">
                {title.trim() || DEFAULT_TITLE}
              </div>
              <div data-testid="preview-message" className="whitespace-pre-line text-sm text-neutral-600">
                {message.trim() || DEFAULT_MESSAGE}
              </div>
            </div>
          </div>
          <hr className="my-3 border-neutral-200" />
          <div className="text-sm font-semibold">Waiting for the technician</div>
          <div className="text-xs text-neutral-600">Read the code below to them on the phone.</div>
          <div className="mt-2 font-mono text-2xl font-bold text-blue-600">123456</div>
        </div>
      </form>
      <ConfirmDialog
        open={confirmReset}
        onClose={() => setConfirmReset(false)}
        onConfirm={() => reset.mutate()}
        title="Reset the splash to the default?"
        confirmLabel="Reset"
        tone="danger"
        loading={reset.isPending}
        error={reset.error}
      >
        The title, the message and the logo go back to EasyRMM&apos;s. This is recorded in the audit log.
      </ConfirmDialog>
    </Card>
  );
}
