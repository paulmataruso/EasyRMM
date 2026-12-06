import { useEffect, useState } from "react";
import { Folder, FileCog } from "lucide-react";
import type { FirewallBrowse, FirewallProgramFiles, FirewallPrograms } from "../../api/types";
import { errorMessage } from "../../api/client";
import { Dialog } from "../Dialog";
import { Button, Field, Input, Select } from "../ui";

/** What a Windows computer offers for the rule's Program, Service and adapter fields (windows_firewall reads). */
export interface WinHost {
  programs: FirewallPrograms["programs"];
  programsLoading: boolean;
  /** The .exe files under a folder. */
  programFiles: (folder: string) => Promise<FirewallProgramFiles>;
  /** Folders and .exe files of one local folder; the local disks when no path is sent. */
  browse: (path?: string) => Promise<FirewallBrowse>;
}

const ANY = "";
const SYSTEM = "System";
const FILE = "file:";
const FOLDER = "folder:";
const OTHER = "__other";
const BROWSE_NOTE = "Store (packaged) apps are not supported here: a rule for one needs its package, which this form cannot set.";

/**
 * The Program of a rule. The drop-down lists the programs installed on the computer (its Uninstall keys), then "Any" and
 * "System". A program that names no file lets the person pick one from its folder; "Browse on this computer…" walks the
 * local disks. Without a computer (the GPO editor) it is a text box.
 */
export function ProgramPicker({ value, onChange, host, error, id }: { value: string; onChange: (v: string) => void; host?: WinHost; error?: string; id: string }) {
  const [mode, setMode] = useState<"" | "other">("");
  const [folder, setFolder] = useState<string | null>(null);
  const [files, setFiles] = useState<FirewallProgramFiles | null>(null);
  const [problem, setProblem] = useState("");
  const [browsing, setBrowsing] = useState(false);

  if (!host) {
    return (
      <Field label="Program" htmlFor={id} error={error} hint="A full path such as C:\Program Files\App\app.exe, or empty for any program.">
        <Input id={id} value={value} onChange={(e) => onChange(e.target.value)} placeholder="Any" />
      </Field>
    );
  }

  const withFile = host.programs.filter((p) => p.executable);
  const folderOnly = host.programs.filter((p) => !p.executable && p.installLocation);
  const listed = value === ANY || value === SYSTEM || withFile.some((p) => p.executable.toLowerCase() === value.toLowerCase());
  const other = mode === "other" || !listed;

  async function pickFolder(path: string) {
    setFolder(path);
    setFiles(null);
    setProblem("");
    try {
      setFiles(await host!.programFiles(path));
    } catch (e) {
      setProblem(errorMessage(e));
    }
  }

  return (
    <Field label="Program" htmlFor={id} error={error} hint={BROWSE_NOTE}>
      <Select
        id={id}
        value={other ? OTHER : value}
        onChange={(e) => {
          const v = e.target.value;
          if (v === OTHER) {
            setMode("other");
            return;
          }
          setMode("");
          if (v.startsWith(FOLDER)) {
            void pickFolder(v.slice(FOLDER.length));
            return;
          }
          setFolder(null);
          onChange(v.startsWith(FILE) ? v.slice(FILE.length) : v);
        }}
      >
        <option value={ANY}>Any program</option>
        <option value={SYSTEM}>System (Windows itself)</option>
        {host.programsLoading && <option disabled>Reading the installed programs…</option>}
        {withFile.length > 0 && (
          <optgroup label="Installed programs">
            {withFile.map((p) => (
              <option key={`${p.name}|${p.executable}`} value={p.executable}>
                {p.name}
                {p.version ? ` ${p.version}` : ""}
              </option>
            ))}
          </optgroup>
        )}
        {folderOnly.length > 0 && (
          <optgroup label="Installed programs: choose the file">
            {folderOnly.map((p) => (
              <option key={`${p.name}|${p.installLocation}`} value={FOLDER + p.installLocation}>
                {p.name}
                {p.version ? ` ${p.version}` : ""}
              </option>
            ))}
          </optgroup>
        )}
        <option value={OTHER}>Other path…</option>
      </Select>
      {other && <Input aria-label="Program path" className="mt-1.5" value={value} onChange={(e) => onChange(e.target.value)} placeholder="C:\Program Files\App\app.exe" />}
      {folder !== null && (
        <div className="mt-1.5 flex flex-col gap-1.5">
          {files === null && !problem && <p className="text-xs text-muted">Reading {folder}…</p>}
          {problem && <p role="alert" className="text-xs text-danger">{problem}</p>}
          {files && files.files.length === 0 && <p className="text-xs text-muted">No program files under {folder}.</p>}
          {files && files.files.length > 0 && (
            <Select aria-label="Program file" value="" onChange={(e) => e.target.value && onChange(e.target.value)}>
              <option value="">Choose the program file…</option>
              {files.files.map((f) => (
                <option key={f.path} value={f.path}>
                  {f.path}
                </option>
              ))}
            </Select>
          )}
          {files?.truncated && <p className="text-xs text-muted">Only the first files are listed; use Browse for the rest.</p>}
        </div>
      )}
      <div>
        <Button type="button" size="sm" className="mt-1.5" onClick={() => setBrowsing(true)}>
          Browse on this computer…
        </Button>
      </div>
      {browsing && (
        <BrowseDialog
          host={host}
          onClose={() => setBrowsing(false)}
          onPick={(p) => {
            setBrowsing(false);
            setMode("");
            onChange(p);
          }}
        />
      )}
    </Field>
  );
}

function BrowseDialog({ host, onClose, onPick }: { host: WinHost; onClose: () => void; onPick: (path: string) => void }) {
  const [at, setAt] = useState<FirewallBrowse | null>(null);
  const [problem, setProblem] = useState("");

  async function go(path?: string) {
    setProblem("");
    try {
      setAt(await host.browse(path));
    } catch (e) {
      setProblem(errorMessage(e));
    }
  }
  useEffect(() => {
    void go();
    // The first listing is the local disks; later ones come from the buttons.
  }, []);
  return (
    <Dialog open onClose={onClose} title="Choose a program on this computer" description="The local disks of the computer. Only program files (.exe) can be chosen." footer={<Button onClick={onClose}>Cancel</Button>}>
      {problem && <p role="alert" className="text-sm text-danger">{problem}</p>}
      {!at && !problem && <p className="text-sm text-muted">Reading the disks…</p>}
      {at && (
        <div className="flex flex-col gap-1 text-sm">
          <p className="break-all font-mono text-xs text-muted">{at.path || "This computer"}</p>
          {(at.path || at.parent) && (
            <Button type="button" size="sm" variant="ghost" onClick={() => void go(at.parent || undefined)}>
              Up
            </Button>
          )}
          <ul className="max-h-72 overflow-y-auto">
            {at.entries.map((e) => (
              <li key={e.path}>
                <button
                  type="button"
                  className="flex w-full items-center gap-2 rounded px-2 py-1 text-left hover:bg-hover"
                  onClick={() => (e.kind === "folder" ? void go(e.path) : onPick(e.path))}
                >
                  {e.kind === "folder" ? <Folder className="size-4 text-muted" aria-hidden /> : <FileCog className="size-4 text-muted" aria-hidden />}
                  <span className="break-all">{e.name}</span>
                </button>
              </li>
            ))}
            {at.entries.length === 0 && <li className="px-2 py-1 text-muted">Nothing here.</li>}
          </ul>
          {at.truncated && <p className="text-xs text-muted">Only the first entries are listed.</p>}
        </div>
      )}
    </Dialog>
  );
}
