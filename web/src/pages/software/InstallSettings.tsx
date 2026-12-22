import type { DetectKind, InstallerType } from "../../api/types";
import { fieldError } from "../../api/client";
import { SelectField, TextField } from "../../components/ui";

/** What a private package records beyond its file (ADR-0119). */
export interface InstallSettingsValue {
  installArgs: string;
  uninstallRun: string;
  detectKind: DetectKind | "program";
  detectValue: string;
}

export const NO_SETTINGS: InstallSettingsValue = { installArgs: "", uninstallRun: "", detectKind: "program", detectValue: "" };

/** The fields that apply to the installer type; the others are cleared by the server's rules, so they are not shown. */
export function InstallSettings({ type, value, onChange, error }: {
  type: InstallerType;
  value: InstallSettingsValue;
  onChange: (v: InstallSettingsValue) => void;
  error: unknown;
}) {
  const windows = type === "msi" || type === "exe" || type === "msix";
  const set = (patch: Partial<InstallSettingsValue>) => onChange({ ...value, ...patch });
  return (
    <>
      {(type === "msi" || type === "exe") && (
        <TextField
          label="Silent install arguments"
          value={value.installArgs}
          onChange={(e) => set({ installArgs: e.target.value })}
          maxLength={1000}
          className="[&_input]:font-mono"
          hint={
            type === "exe"
              ? "Passed to the installer as written. Empty runs it with /S. Do not put secrets here: they are kept with the job."
              : "Added after /qn /norestart, as written, such as ADDLOCAL=ALL. Do not put secrets here: they are kept with the job."
          }
          error={fieldError(error, "installArgs")}
        />
      )}
      {type === "exe" && (
        <TextField
          label="Uninstall command (optional)"
          value={value.uninstallRun}
          onChange={(e) => set({ uninstallRun: e.target.value })}
          maxLength={1000}
          className="[&_input]:font-mono"
          placeholder={'"C:\\Program Files\\App\\uninstall.exe" /S'}
          hint="The program on the computer that removes it. Without one, EasyRMM cannot uninstall an .exe."
          error={fieldError(error, "uninstallRun")}
        />
      )}
      {type === "msix" ? (
        <p className="text-xs text-muted">An .msix is detected and removed by the package name in its manifest, for every user of the computer.</p>
      ) : (
        <div className="grid gap-4 sm:grid-cols-2">
          <SelectField
            label="Installed when"
            value={value.detectKind}
            onChange={(e) => set({ detectKind: e.target.value as InstallSettingsValue["detectKind"], detectValue: "" })}
            error={fieldError(error, "detectKind")}
          >
            <option value="program">The program name is in the inventory</option>
            <option value="file">A file exists</option>
            {windows && <option value="registry">A registry key exists</option>}
          </SelectField>
          {value.detectKind !== "program" && (
            <TextField
              label={value.detectKind === "file" ? "File path" : "Registry key"}
              value={value.detectValue}
              onChange={(e) => set({ detectValue: e.target.value })}
              required
              maxLength={500}
              className="[&_input]:font-mono"
              placeholder={value.detectKind === "registry" ? "HKLM\\SOFTWARE\\Acme\\App" : windows ? "C:\\Program Files\\Acme\\app.exe" : "/usr/bin/acme"}
              hint="The computer checks it before installing, and again afterwards."
              error={fieldError(error, "detectValue")}
            />
          )}
        </div>
      )}
    </>
  );
}
