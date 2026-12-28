/**
 * The answer to a refusal that says a folder is missing: ask for it to be made. The same words wherever a folder is typed. The host makes
 * only the missing levels, and never in Windows, Program Files or ProgramData.
 */
export function CreateFolderTick({ checked, onChange }: { checked: boolean; onChange: (v: boolean) => void }) {
  return (
    <label className="flex items-center gap-2 text-sm">
      <input type="checkbox" checked={checked} onChange={(e) => onChange(e.target.checked)} />
      Create this folder
    </label>
  );
}

/** True when a refusal says the folder is missing: the Hyper-V scripts answer folder_missing, File shares path_not_found. */
export const folderIsMissing = (error: Error | null) => {
  const code = (error as (Error & { code?: string }) | null)?.code;
  return code === "folder_missing" || code === "path_not_found";
};
