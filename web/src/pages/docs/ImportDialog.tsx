// Import contacts or assets from a CSV file (ADR-0066, slice 6). The file is checked first without changing anything,
// each problem is listed by row, and only a clean file can be imported.

import { useRef, useState } from "react";
import { Download, FileUp } from "lucide-react";
import { api, apiUrl } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { ImportResult } from "../../api/customFieldTypes";
import { Dialog } from "../../components/Dialog";
import { useToast } from "../../components/Toast";
import { Alert, Button, InlineError, TableWrap } from "../../components/ui";

const KIND_TEXT = {
  contacts: {
    title: "Import contacts",
    columns: "id, site, name, job_title, email, office_phone, mobile_phone, note, priority, emergency",
  },
  assets: {
    title: "Import assets",
    columns: "id, site, kind, status, notes, name, manufacturer, model, serial_number, sku, chassis_type, asset_tag, smbios_uuid, purchase_date, warranty_expiry, warranty_status, os_eol_date",
  },
} as const;

export function ImportDialog({ organizationId, kind, onClose }: { organizationId: string; kind: "contacts" | "assets"; onClose: () => void }) {
  const toast = useToast();
  const input = useRef<HTMLInputElement>(null);
  const [file, setFile] = useState<File | null>(null);
  const [result, setResult] = useState<ImportResult | null>(null);
  // Rows whose notes have lines that look like secrets are a problem unless this is allowed.
  const [allowSecrets, setAllowSecrets] = useState(false);
  const text = KIND_TEXT[kind];
  const path = `/organizations/${organizationId}/${kind}/import`;
  const run = useApiMutation(
    ({ f, dryRun, allow }: { f: File; dryRun: boolean; allow: boolean }) =>
      api.upload<ImportResult>(path, f, { params: allow ? { dryRun, acknowledgeSecrets: true } : { dryRun } }),
    {
      invalidate: (r) => (r.applied ? [`/organizations/${organizationId}/${kind}`, "/audit"] : []),
      onSuccess: (r) => {
        setResult(r);
        if (r.applied) {
          toast.success(`Imported ${r.rows} rows: ${r.created} added, ${r.updated} changed.`);
          onClose();
        }
      },
    },
  );
  const choose = (f: File | undefined) => {
    if (!f) return;
    setFile(f);
    setResult(null);
    run.mutate({ f, dryRun: true, allow: allowSecrets });
  };
  const clean = result !== null && result.errors.length === 0 && result.rows > 0;
  return (
    <Dialog
      open
      onClose={onClose}
      size="lg"
      title={text.title}
      description="Choose a CSV file. It is checked first, and nothing changes until you confirm."
      footer={
        <>
          <Button onClick={onClose}>Cancel</Button>
          <Button variant="primary" disabled={!clean || !file} loading={run.isPending && run.variables?.dryRun === false} onClick={() => file && run.mutate({ f: file, dryRun: false, allow: allowSecrets })}>
            {clean ? `Import ${result.rows} rows` : "Import"}
          </Button>
        </>
      }
    >
      <div className="flex flex-col gap-3 text-sm">
        <p>
          The first line names the columns: <span className="font-mono text-xs">{text.columns}</span>. A row with an <span className="font-mono">id</span> from an export changes that record; any other row adds one. An empty cell leaves what is there. At most 5,000 rows and 5 MiB.
        </p>
        <div className="flex flex-wrap gap-2">
          <input
            ref={input}
            type="file"
            accept=".csv,text/csv"
            className="sr-only"
            aria-label="Choose a CSV file"
            tabIndex={-1}
            onChange={(e) => {
              choose(e.target.files?.[0]);
              e.target.value = "";
            }}
          />
          <Button icon={<FileUp className="size-4" aria-hidden />} onClick={() => input.current?.click()} loading={run.isPending && run.variables?.dryRun === true}>
            {file ? "Choose another file" : "Choose a file"}
          </Button>
          <a href={apiUrl(`/organizations/${organizationId}/${kind}/export`)} download className="inline-flex">
            <span className="inline-flex h-8.5 items-center gap-1.5 rounded-md border border-line bg-surface px-3.5 text-sm font-medium shadow-xs hover:bg-hover">
              <Download className="size-4" aria-hidden /> Download the current {kind} as CSV
            </span>
          </a>
        </div>
        {file && <p className="text-muted">{file.name}</p>}
        <label className="flex items-start gap-2">
          <input
            type="checkbox"
            className="mt-0.5"
            checked={allowSecrets}
            onChange={(e) => {
              setAllowSecrets(e.target.checked);
              setResult(null);
              if (file) run.mutate({ f: file, dryRun: true, allow: e.target.checked });
            }}
          />
          <span>
            Import notes that look like passwords, keys or tokens anyway
            <span className="block text-muted">Rows with such lines are listed as problems until this is checked. Store secrets in credentials instead.</span>
          </span>
        </label>
        <InlineError error={run.error} fields={["file"]} />
        {result && result.errors.length === 0 && (
          <Alert tone="ok" title="The file is ready to import">
            {result.rows} rows: {result.created} to add, {result.updated} to change, {result.unchanged} already as they are.
          </Alert>
        )}
        {result && result.errors.length > 0 && (
          <>
            <Alert tone="danger" title="Nothing will be imported until these are fixed">
              {result.errors.length} {result.errors.length === 1 ? "row has" : "rows have"} a problem{result.errors.length >= 200 ? " (the first 200 are listed)" : ""}.
            </Alert>
            <TableWrap>
              <table className="w-full text-sm" aria-label="Problems in the file">
                <thead>
                  <tr>
                    <th className="px-3 py-1.5 text-left text-xs uppercase text-muted">Row</th>
                    <th className="px-3 py-1.5 text-left text-xs uppercase text-muted">Column</th>
                    <th className="px-3 py-1.5 text-left text-xs uppercase text-muted">Problem</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-line">
                  {result.errors.map((e, i) => (
                    <tr key={i}>
                      <td className="px-3 py-1.5">{e.row}</td>
                      <td className="px-3 py-1.5 font-mono">{e.column ?? ""}</td>
                      <td className="px-3 py-1.5">{e.message}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </TableWrap>
          </>
        )}
      </div>
    </Dialog>
  );
}
