import { useEffect, useRef, useState, type FormEvent } from "react";
import { api } from "../../api/client";
import { apiUrl } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import { ConfirmDialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Button, Card, ErrorState, InlineError, SelectField, Spinner, TextField, TextareaField } from "../../components/ui";

/** What the runner shows until the server's branding arrives, and where a field is empty (ADR-0080). */
export const DEFAULT_TITLE = "EasyRMM remote support";
export const DEFAULT_MESSAGE = "A technician is about to help you with this computer.";
export const MAX_TITLE = 60;
export const MAX_MESSAGE = 300;
/** The Direct engine overlay bar's default template and its bound (ADR-0145). */
export const DEFAULT_BANNER = "%technician% is controlling this computer";
export const MAX_BANNER = 120;
/** A CSS hex colour, #rgb or #rrggbb; empty means the built-in EasyRMM accent. */
const HEX = /^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/;
/** The server refuses a larger file; the page says so before sending it. */
export const MAX_LOGO_BYTES = 2 * 1024 * 1024;

/**
 * The logo preview is only ever a blob: object URL of the file the admin just chose, or our own
 * same-origin branding path; neither ever carries an HTML metacharacter, so reject any candidate
 * that does before it reaches the <img> src. Defends against, and clears, CodeQL js/xss-through-dom.
 */
export function safeLogoSrc(url: string | null | undefined): string | undefined {
  if (!url) return undefined;
  if (/["'&<>]/.test(url)) return undefined;
  return url;
}

export interface QuickAssistBranding {
  title: string;
  message: string;
  hasLogo: boolean;
  logoSha256?: string;
  /** The runner app's colour scheme (ADR-0145): "dark" (default) or "light". */
  theme?: "dark" | "light" | "";
  /** Its accent colour, a hex colour; empty means the built-in EasyRMM accent. */
  accent?: string;
  /** The Direct engine overlay bar's template; empty shows the default. */
  banner?: string;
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
  const [theme, setTheme] = useState<"dark" | "light">("dark");
  const [accent, setAccent] = useState("");
  const [banner, setBanner] = useState("");
  const [file, setFile] = useState<File | null>(null);
  const [fileError, setFileError] = useState<string | null>(null);
  const [preview, setPreview] = useState<string | null>(null);
  const [confirmReset, setConfirmReset] = useState(false);
  const picker = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (q.data) {
      setTitle(q.data.title);
      setMessage(q.data.message);
      setTheme(q.data.theme === "light" ? "light" : "dark");
      setAccent(q.data.accent ?? "");
      setBanner(q.data.banner ?? "");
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
      if (!q.data) return;
      const body: Record<string, string> = {};
      // Title and message travel together, as they always have; the v2 appearance fields only when they change.
      if (title !== q.data.title || message !== q.data.message) {
        body.title = title;
        body.message = message;
      }
      if (theme !== (q.data.theme === "light" ? "light" : "dark")) body.theme = theme;
      if (accent !== (q.data.accent ?? "")) body.accent = accent;
      if (banner !== (q.data.banner ?? "")) body.banner = banner;
      if (Object.keys(body).length > 0) await api.put("/quickassist/branding", body);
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

  const currentTheme = q.data.theme === "light" ? "light" : "dark";
  const accentBad = accent.trim() !== "" && !HEX.test(accent.trim());
  const bannerLong = [...banner].length > MAX_BANNER;
  const dirty =
    title !== q.data.title || message !== q.data.message || file !== null || theme !== currentTheme || accent !== (q.data.accent ?? "") || banner !== (q.data.banner ?? "");
  const titleLong = [...title].length > MAX_TITLE;
  const messageLong = [...message].length > MAX_MESSAGE;
  const customised = q.data.title !== "" || q.data.message !== "" || q.data.hasLogo || currentTheme !== "dark" || (q.data.accent ?? "") !== "" || (q.data.banner ?? "") !== "";
  const logoSrc = safeLogoSrc(preview ?? (q.data.hasLogo ? `${apiUrl("/quickassist/branding/logo")}?v=${q.data.logoSha256 ?? ""}` : null));
  const badInput = titleLong || messageLong || accentBad || bannerLong;
  const accentColor = HEX.test(accent.trim()) ? accent.trim() : "#2563eb";
  // The overlay bar preview with sample values in place of the variables the controlled computer fills in at session start.
  const bannerPreview = (banner.trim() || DEFAULT_BANNER)
    .replaceAll("%technician%", "Alex Chen")
    .replaceAll("%user%", "jsmith")
    .replaceAll("%computer%", "FRONT-DESK")
    .replaceAll("%company%", title.trim() || "EasyRMM");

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
    if (dirty && !badInput) save.mutate();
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
          <SelectField
            label="App theme"
            value={theme}
            onChange={(e) => setTheme(e.target.value === "light" ? "light" : "dark")}
            hint="The colour scheme of the support program the user runs. Dark by default, to match the EasyRMM console."
          >
            <option value="dark">Dark (default)</option>
            <option value="light">Light</option>
          </SelectField>
          <TextField
            label="Accent colour"
            value={accent}
            placeholder="#2563eb"
            onChange={(e) => setAccent(e.target.value)}
            hint="A hex colour like #2563eb. Empty uses the built-in EasyRMM blue."
            error={accentBad ? "Use a hex colour like #2563eb, or leave it empty." : undefined}
          />
          <TextField
            label="Overlay bar text"
            value={banner}
            maxLength={MAX_BANNER + 20}
            placeholder={DEFAULT_BANNER}
            onChange={(e) => setBanner(e.target.value)}
            hint={`${[...banner].length} of ${MAX_BANNER}. The red bar on the user's screen during a Direct session. Variables: %technician%, %user%, %computer%, %company%. Empty shows the default.`}
            error={bannerLong ? `Use at most ${MAX_BANNER} characters.` : undefined}
          />
          {(save.error || removeLogo.error) && <InlineError error={save.error ?? removeLogo.error} />}
          <div className="flex flex-wrap gap-2">
            <Button type="submit" disabled={!dirty || badInput || save.isPending}>
              Save splash
            </Button>
            <Button onClick={() => setConfirmReset(true)} disabled={!customised || reset.isPending}>
              Reset to default
            </Button>
          </div>
        </div>
        <div className="space-y-3">
          <div
            aria-label="Preview of the splash window"
            className={
              theme === "dark"
                ? "self-start rounded-lg border border-line bg-neutral-900 p-4 text-neutral-100 shadow-xs"
                : "self-start rounded-lg border border-line bg-white p-4 text-neutral-900 shadow-xs"
            }
          >
            <div className="flex items-start gap-3">
              {logoSrc ? (
                <img src={logoSrc} alt="" className="size-16 shrink-0 object-contain" />
              ) : (
                <div aria-hidden className="grid size-16 shrink-0 place-items-center rounded-xl text-3xl font-bold text-white" style={{ backgroundColor: accentColor }}>
                  E
                </div>
              )}
              <div className="min-w-0">
                <div data-testid="preview-title" className="truncate text-lg font-semibold">
                  {title.trim() || DEFAULT_TITLE}
                </div>
                <div data-testid="preview-message" className={theme === "dark" ? "whitespace-pre-line text-sm text-neutral-400" : "whitespace-pre-line text-sm text-neutral-600"}>
                  {message.trim() || DEFAULT_MESSAGE}
                </div>
              </div>
            </div>
            <hr className={theme === "dark" ? "my-3 border-neutral-700" : "my-3 border-neutral-200"} />
            <div className="text-sm font-semibold">Waiting for the technician</div>
            <div className={theme === "dark" ? "text-xs text-neutral-400" : "text-xs text-neutral-600"}>Read the code below to them on the phone.</div>
            <div className="mt-2 font-mono text-2xl font-bold" style={{ color: accentColor }}>
              123456
            </div>
          </div>
          <div aria-label="Preview of the Direct session overlay bar">
            <div className="mb-1 text-xs text-muted">The red bar on the user&apos;s screen during a Direct session. Variables are filled in when the session starts.</div>
            <div className="rounded-md border-2 border-red-600 p-1">
              <div className="rounded bg-red-600 px-2 py-1 text-center text-xs font-medium text-white" data-testid="banner-preview">
                {bannerPreview}
              </div>
            </div>
          </div>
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
