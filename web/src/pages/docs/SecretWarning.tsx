// The warning on text that looks like a secret (ADR-0066, "Secrets in text"), for the forms of contacts, places and assets:
// the save was refused once with the numbers of the lines, never their text; the person may go back and edit, or save anyway.
// Pages have their own editor with the same wording.

import { ApiError } from "../../api/client";
import { Dialog } from "../../components/Dialog";
import { Button } from "../../components/ui";

/** The lines a refused save named, or null when the error is not the warning. */
export function secretLines(error: unknown): number[] | null {
  return error instanceof ApiError && error.code === "secret_like_text" ? error.lines : null;
}

/** Where a person adds a password manager reference for an organization or a site: the Credentials tab. */
export function referencesHref(level: "organization" | "site", id: string): string {
  return level === "site" ? `/sites/${id}?tab=credentials` : `/organizations/${id}?tab=credentials`;
}

export function SecretWarning({ error, text, what, saving, onBack, onConfirm, referenceHref }: {
  error: unknown;
  /** The text whose lines were named, as it was sent. */
  text: string;
  /** Where the text is kept: "a note", "a name". */
  what: string;
  saving: boolean;
  onBack: () => void;
  onConfirm: () => void;
  /** Where to add a password manager reference instead, opened in a new tab so that the unsaved text stays. */
  referenceHref?: string;
}) {
  const lines = secretLines(error);
  const all = text.split("\n");
  return (
    <Dialog
      open={lines !== null}
      onClose={onBack}
      title="This looks like a password or a key"
      description={`Notes are read by many people and kept in the record. A secret belongs in a credential, where it is sealed and every read is recorded.`}
      footer={
        <>
          <Button onClick={onBack}>Go back and edit</Button>
          <Button variant="danger" loading={saving} onClick={onConfirm}>
            Save anyway
          </Button>
        </>
      }
    >
      <ul aria-label="Lines that look like secrets" className="max-h-60 overflow-auto rounded border border-line p-2 font-mono text-xs">
        {(lines ?? []).map((n) => (
          <li key={n}>
            Line {n}: {all[n - 1] ?? ""}
          </li>
        ))}
      </ul>
      <p className="mt-2 text-sm text-muted">
        Store it in a credential, or note where it is kept in a password manager reference, both on the Credentials tab. Then remove it from {what}.
      </p>
      {referenceHref && (
        <p className="mt-2 text-sm">
          <a href={referenceHref} target="_blank" rel="noopener noreferrer" className="text-accent underline">
            Add a password manager reference instead
          </a>
        </p>
      )}
    </Dialog>
  );
}
