import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Dialog } from "../../../../../components/Dialog";
import { useToast } from "../../../../../components/Toast";
import { Alert, Button, Field, InlineError, Input } from "../../../../../components/ui";
import { confirmText } from "../../winmod";
import { FolderField } from "./FolderField";
import { isSha256, joinPath, nameFromUrl, nameProblem, urlProblem } from "./images";
import { useTransferRun } from "./useTransfer";

/**
 * Downloads a DVD image to the host (ADR-0117, WP-I). The host fetches it, through its own network, into a partial file in a folder of its own, checks its
 * SHA-256 against the one given here, and only then gives it its name: an image that does not match is deleted and never named. The address must be https and
 * name a host on the internet; nothing of a private network is ever fetched.
 */
export function FetchImageDialog({ device, folder, onClose }: { device: Device; folder: string; onClose: () => void }) {
  const toast = useToast();
  const [url, setUrl] = useState("");
  const [sha, setSha] = useState("");
  const [name, setName] = useState("");
  const [dir, setDir] = useState(folder);
  const [typed, setTyped] = useState("");
  const run = useTransferRun(device, "hyperv.iso_fetch");
  const fileName = name.trim() || nameFromUrl(url);
  const path = joinPath(dir, fileName);
  const problems = [urlProblem(url), sha.trim() !== "" && !isSha256(sha) ? "The SHA-256 is 64 hexadecimal digits." : "", nameProblem(fileName)].filter(Boolean);
  const ready = url.trim() !== "" && isSha256(sha) && path !== "" && problems.length === 0 && typed.trim() === path;
  function start() {
    run.mutate(
      { params: { url: url.trim(), sha256: sha.trim().toLowerCase(), path }, confirm: confirmText("hyperv.iso_fetch", path) },
      {
        onSuccess: () => {
          toast.success(`Downloading ${fileName}. Follow it in Tasks.`);
          onClose();
        },
      },
    );
  }
  return (
    <Dialog
      open
      onClose={onClose}
      title="Download a DVD image"
      size="md"
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={!ready || run.isPending} loading={run.isPending} onClick={start}>
            Download
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <p>
          The host downloads the image itself. It is written to a partial file and is given its name only when its SHA-256 matches the one you give; a file that does not match is
          deleted. Take the SHA-256 from the publisher&apos;s own page.
        </p>
        <Field label="Address (https)" error={urlProblem(url) || undefined}>
          <Input aria-label="Address" value={url} onChange={(e) => setUrl(e.target.value)} placeholder="https://releases.example.com/image.iso" className="font-mono" autoComplete="off" />
        </Field>
        <Field label="SHA-256" error={sha.trim() !== "" && !isSha256(sha) ? "A SHA-256 is 64 hexadecimal digits." : undefined}>
          <Input aria-label="SHA-256" value={sha} onChange={(e) => setSha(e.target.value)} className="font-mono" autoComplete="off" spellCheck={false} />
        </Field>
        <FolderField device={device} label="Save into this folder" value={dir} onChange={setDir} neededMb={0} />
        <Field label="File name" hint={name.trim() === "" && nameFromUrl(url) ? "Taken from the address." : undefined} error={nameProblem(fileName) || undefined}>
          <Input aria-label="File name" value={name} onChange={(e) => setName(e.target.value)} placeholder={nameFromUrl(url) || "image.iso"} className="font-mono" autoComplete="off" />
        </Field>
        {path !== "" && (
          <Field label={`Type ${path} to confirm`}>
            <Input aria-label="Path to confirm" value={typed} onChange={(e) => setTyped(e.target.value)} autoComplete="off" className="font-mono" />
          </Field>
        )}
        <Alert tone="info">At most 16 GiB. The download goes on if the agent restarts, holds the host&apos;s reboots while it runs, and shows in Tasks.</Alert>
        <InlineError error={run.error} />
      </div>
    </Dialog>
  );
}
