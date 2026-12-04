import { api } from "../../../api/client";
import { useApiMutation } from "../../../api/hooks";
import { useToast } from "../../../components/Toast";
import { Button, InlineError } from "../../../components/ui";
import { DETERMINATION_WORDS } from "./cmmcText";
import type { Determination } from "../../../api/types";

/**
 * Copies the old whole-requirement determination to each objective that has none, as a starting point. The server
 * keeps who decided and why, says in each note that it was copied, and writes it to the audit log.
 */
export function CopyWholeButton({ base, reqId, determination }: { base: string; reqId: string; determination?: Determination }) {
  const toast = useToast();
  const copy = useApiMutation(() => api.post<{ copied: number }>(`${base}/requirements/${encodeURIComponent(reqId)}/copy-whole-determination`), {
    invalidate: [base],
    onSuccess: (r) => toast.success(`Copied to ${r.copied} objective(s). Check each one.`),
  });
  const word = determination ? DETERMINATION_WORDS[determination].label.toLowerCase() : "";
  return (
    <span className="inline-flex flex-col items-start gap-1">
      <Button loading={copy.isPending} onClick={() => copy.mutate(undefined)} title="Each objective that has no determination gets the old one, to check and change.">
        {word ? `Copy "${word}" to each objective` : "Copy to each objective"}
      </Button>
      <InlineError error={copy.error} />
    </span>
  );
}
