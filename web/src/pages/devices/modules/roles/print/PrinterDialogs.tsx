import { useState } from "react";
import type { Device } from "../../../../../api/types";
import { SelectField, TextField } from "../../../../../components/ui";
import { FormDialog, type Change } from "../kit";

const KEEP = "";

/** A printer's default duplex, paper size and colour: what a job gets when its sender chooses nothing. Empty means "leave as it is". */
export function DefaultsDialog({ device, printer, change, onClose }: { device: Device; printer: string; change: Change; onClose: () => void }) {
  const [duplex, setDuplex] = useState(KEEP);
  const [paper, setPaper] = useState(KEEP);
  const [color, setColor] = useState(KEEP);
  return (
    <FormDialog
      title="Printer defaults"
      description={printer}
      label="Save defaults"
      device={device}
      change={change}
      onClose={onClose}
      valid={duplex !== KEEP || paper !== KEEP || color !== KEEP}
      build={() => ({
        action: "print.printer_defaults_set",
        confirmed: true,
        params: {
          printer,
          ...(duplex !== KEEP && { duplexingMode: duplex }),
          ...(paper !== KEEP && { paperSize: paper }),
          ...(color !== KEEP && { color: color === "color" }),
        },
      })}
    >
      <SelectField label="Sides" value={duplex} onChange={(e) => setDuplex(e.target.value)}>
        <option value={KEEP}>Leave as it is</option>
        <option value="OneSided">One side</option>
        <option value="TwoSidedLongEdge">Both sides, flip on the long edge</option>
        <option value="TwoSidedShortEdge">Both sides, flip on the short edge</option>
      </SelectField>
      <SelectField label="Paper size" value={paper} onChange={(e) => setPaper(e.target.value)}>
        <option value={KEEP}>Leave as it is</option>
        {["Letter", "Legal", "Executive", "A3", "A4", "A5"].map((p) => (
          <option key={p}>{p}</option>
        ))}
      </SelectField>
      <SelectField label="Colour" value={color} onChange={(e) => setColor(e.target.value)}>
        <option value={KEEP}>Leave as it is</option>
        <option value="color">Colour</option>
        <option value="mono">Black and white</option>
      </SelectField>
    </FormDialog>
  );
}

/** Renames a printer. Its share name does not change, so people who print to the share keep printing. */
export function RenameDialog({ device, printer, change, onClose }: { device: Device; printer: string; change: Change; onClose: () => void }) {
  const [name, setName] = useState(printer);
  const next = name.trim();
  return (
    <FormDialog
      title="Rename printer"
      description={printer}
      label="Rename"
      device={device}
      change={change}
      onClose={onClose}
      valid={next !== "" && next !== printer}
      build={() => ({ action: "print.printer_rename", confirmed: true, params: { printer, newName: next } })}
    >
      <TextField label="New name" value={name} onChange={(e) => setName(e.target.value)} hint="Letters, digits, spaces and . _ - @ $ ' ( ) # + , &" required />
    </FormDialog>
  );
}
