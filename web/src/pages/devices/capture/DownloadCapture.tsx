import { useState } from "react";
import { Download } from "lucide-react";
import { api, apiUrl, errorMessage } from "../../../api/client";
import { useToast } from "../../../components/Toast";
import { Button } from "../../../components/ui";

/**
 * Downloads a capture as the file it is, for Wireshark. A capture can be a gigabyte, so the browser downloads it as it
 * does a link, not from memory: the second factor is asked for first (the check the server answers only while the step-up
 * lasts), and the download follows at once. The server records it.
 */
export function DownloadCapture({ id, label = "Download .pcap" }: { id: string; label?: string }) {
  const toast = useToast();
  const [busy, setBusy] = useState(false);
  async function save() {
    setBusy(true);
    try {
      await api.post("/auth/step-up/check");
      const a = document.createElement("a");
      a.href = apiUrl(`/captures/${id}/download`);
      document.body.appendChild(a);
      a.click();
      a.remove();
    } catch (e) {
      toast.error(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }
  return (
    <Button size="sm" loading={busy} icon={<Download className="size-3.5" aria-hidden />} onClick={() => void save()}>
      {label}
    </Button>
  );
}
