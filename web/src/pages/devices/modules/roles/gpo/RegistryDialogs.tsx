import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { Alert, SelectField, TextField, TextareaField } from "../../../../../components/ui";
import { GpoChangeDialog } from "./GpoChange";
import {
  boxValue, PREF_ACTION_HELP, REG_TYPE_HELP, REG_TYPES, registryKeyError, registryNameError, registryValueError, wireValue,
  type PrefAction, type RegEntry, type RegScope, type RegType,
} from "./registry";
import type { Gpo } from "./types";

type Mode = "policy" | "preference";

/** The versions a GPO was read at: the change refuses if they have moved. */
const expect = (g: Gpo) => ({ expectComputerVersion: g.computer.directory, expectUserVersion: g.user.directory });

function asType(t: string): RegType {
  return (REG_TYPES as readonly string[]).includes(t) ? (t as RegType) : "String";
}

/** Set a registry policy or preference: a new one, or the change of a listed one. */
export function RegistrySetDialog({
  device, gpo, mode, scope, entry, defaultKey, onClose,
}: {
  device: Device;
  gpo: Gpo;
  mode: Mode;
  scope: RegScope;
  entry?: RegEntry;
  defaultKey: string;
  onClose: () => void;
}) {
  const [key, setKey] = useState(entry?.key || defaultKey);
  const [name, setName] = useState(entry?.name ?? "");
  const [type, setType] = useState<RegType>(asType(entry?.type ?? "String"));
  const [value, setValue] = useState(entry ? boxValue(entry.type, entry.value) : "");
  const [disable, setDisable] = useState(false);
  const [action, setAction] = useState<PrefAction>("Update");
  const noValue = (mode === "policy" && disable) || (mode === "preference" && action === "Delete");
  const errors = [registryKeyError(scope, key), registryNameError(name), noValue ? "" : registryValueError(type, wireValue(type, value))].filter(Boolean);
  const params: Record<string, unknown> = {
    id: gpo.id, scope, key: key.trim(), valueName: name, ...expect(gpo),
    ...(noValue ? {} : { type, value: wireValue(type, value) }),
    ...(mode === "policy" ? (disable ? { disable: true } : {}) : { action }),
  };
  const what = mode === "policy" ? "policy" : "preference";
  return (
    <GpoChangeDialog
      device={device}
      title={entry ? `Change the registry ${what} ${entry.name}` : `Add a registry ${what}`}
      description={gpo.name}
      label="Save"
      valid={errors.length === 0}
      onClose={onClose}
      op={{ action: mode === "policy" ? "reg_set" : "pref_set", params, subject: `${gpo.name}: ${key.trim()}\\${name}` }}
      defaultName={gpo.default ? gpo.name : undefined}
    >
      <TextField label="Key" value={key} onChange={(e) => setKey(e.target.value)} error={key !== "" ? registryKeyError(scope, key) || undefined : undefined} required />
      <TextField label="Value name" value={name} onChange={(e) => setName(e.target.value)} error={name !== "" ? registryNameError(name) || undefined : undefined} required />
      {mode === "policy" ? (
        <label className="flex items-center gap-2 text-sm">
          <input type="checkbox" checked={disable} onChange={(e) => setDisable(e.target.checked)} /> Disabled: tell computers to delete this value
        </label>
      ) : (
        <SelectField label="Action" value={action} onChange={(e) => setAction(e.target.value as PrefAction)}>
          {(Object.keys(PREF_ACTION_HELP) as PrefAction[]).map((a) => (
            <option key={a} value={a}>{PREF_ACTION_HELP[a]}</option>
          ))}
        </SelectField>
      )}
      {!noValue && (
        <>
          <SelectField label="Type" value={type} onChange={(e) => setType(e.target.value as RegType)} hint={REG_TYPE_HELP[type]}>
            {REG_TYPES.map((t) => (
              <option key={t} value={t}>{t}</option>
            ))}
          </SelectField>
          {type === "MultiString" ? (
            <TextareaField label="Value" value={value} onChange={(e) => setValue(e.target.value)} rows={3} />
          ) : (
            <TextField
              label="Value"
              value={value}
              onChange={(e) => setValue(e.target.value)}
              error={value !== "" ? registryValueError(type, value) || undefined : undefined}
            />
          )}
        </>
      )}
      <Alert tone="info">
        {mode === "policy"
          ? "A policy is enforced: the computer or user cannot keep another value while the GPO applies."
          : "A preference sets the value once. The computer or user can change it afterwards."}
      </Alert>
    </GpoChangeDialog>
  );
}

/** Return a registry policy, or remove a registry preference, from the GPO. */
export function RegistryRemoveDialog({
  device, gpo, mode, scope, entry, onClose,
}: {
  device: Device;
  gpo: Gpo;
  mode: Mode;
  scope: RegScope;
  entry: RegEntry;
  onClose: () => void;
}) {
  return (
    <GpoChangeDialog
      device={device}
      title={mode === "policy" ? `Return ${entry.name} to Not Configured` : `Remove the preference ${entry.name}`}
      description={`${gpo.name}: ${entry.key}`}
      label={mode === "policy" ? "Not configured" : "Remove"}
      danger
      onClose={onClose}
      op={{
        action: mode === "policy" ? "reg_remove" : "pref_remove",
        params: { id: gpo.id, scope, key: entry.key, valueName: entry.name, ...expect(gpo) },
        subject: `${gpo.name}: ${entry.key}\\${entry.name}`,
      }}
      defaultName={gpo.default ? gpo.name : undefined}
    >
      <p className="text-sm">
        The value <strong>{entry.name}</strong> is taken out of this GPO. Computers stop receiving it the next time they refresh. A backup is
        kept and the Backups list restores it.
      </p>
    </GpoChangeDialog>
  );
}
