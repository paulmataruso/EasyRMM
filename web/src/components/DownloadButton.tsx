import { useState } from "react";
import { Download } from "lucide-react";
import { download, errorMessage, saveDownload } from "../api/client";
import { useToast } from "./Toast";
import { Button } from "./ui";

/**
 * A button that saves a file the server sends. A browser link cannot ask for a second factor, so the file is fetched
 * here: the step-up dialog opens when the server asks for it (ADR-0055, ADR-0063), and the file is saved once it is
 * confirmed.
 */
export function DownloadButton({ path, params, label, ariaLabel }: { path: string; params?: Record<string, string>; label: string; ariaLabel?: string }) {
  const toast = useToast();
  const [busy, setBusy] = useState(false);
  const save = async () => {
    setBusy(true);
    try {
      saveDownload(await download(path, params));
    } catch (e) {
      toast.error(errorMessage(e));
    } finally {
      setBusy(false);
    }
  };
  return (
    <Button size="sm" aria-label={ariaLabel} loading={busy} onClick={() => void save()} icon={<Download className="size-3.5" aria-hidden />}>
      {label}
    </Button>
  );
}
