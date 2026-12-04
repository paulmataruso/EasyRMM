import type { RegistryOutcome, RegistryValue, RegistryValueIn } from "../../../api/types";

/** The types the editor writes (ADR-0067, Types), in the order Registry Editor lists them. */
export const EDITABLE_TYPES: { type: number; name: string }[] = [
  { type: 1, name: "REG_SZ (text)" },
  { type: 2, name: "REG_EXPAND_SZ (text with %variables%)" },
  { type: 7, name: "REG_MULTI_SZ (list of text)" },
  { type: 4, name: "REG_DWORD (32-bit number)" },
  { type: 11, name: "REG_QWORD (64-bit number)" },
  { type: 3, name: "REG_BINARY (bytes)" },
];

export const isEditableType = (t: number) => EDITABLE_TYPES.some((e) => e.type === t);

/** What the person types, as text, for each field a type may use. */
export interface ValueForm {
  type: number;
  text: string;
  /** One item per line. */
  items: string;
  /** A number: decimal, or hex with 0x. */
  number: string;
  /** Bytes as hex, with or without spaces. */
  hex: string;
}

export const EMPTY_FORM: ValueForm = { type: 1, text: "", items: "", number: "0", hex: "" };

function toHex(b64: string): string {
  let raw: string;
  try {
    raw = atob(b64);
  } catch {
    return "";
  }
  const out: string[] = [];
  for (let i = 0; i < raw.length; i++) out.push(raw.charCodeAt(i).toString(16).padStart(2, "0"));
  return out.join(" ");
}

/** The form an existing value starts from. */
export function formOf(v: RegistryValue): ValueForm {
  const f: ValueForm = { ...EMPTY_FORM, type: v.type };
  if (v.text !== undefined) f.text = v.text;
  if (v.items) f.items = v.items.join("\n");
  if (v.number !== undefined) f.number = String(v.number);
  if (v.decimal !== undefined) f.number = v.decimal;
  if (v.base64 !== undefined) f.hex = toHex(v.base64);
  return f;
}

const hasNul = (s: string) => s.includes("\u0000");

/** Turns the form into the value the server takes, or says what is wrong in plain words. */
export function valueOfForm(f: ValueForm): { value: RegistryValueIn } | { error: string } {
  switch (f.type) {
    case 1:
    case 2:
      if (hasNul(f.text)) return { error: "Text cannot hold a NUL character." };
      return { value: { text: f.text } };
    case 7: {
      const items = f.items.split(/\r?\n/);
      if (items.length === 1 && items[0] === "") return { value: { items: [] } };
      if (items.some((i) => i === "")) return { error: "A list cannot have an empty line." };
      if (items.some(hasNul)) return { error: "A list item cannot hold a NUL character." };
      return { value: { items } };
    }
    case 4: {
      const t = f.number.trim();
      if (!/^(0x[0-9a-f]{1,8}|[0-9]{1,10})$/i.test(t)) return { error: "Type a whole number from 0 to 4294967295, or hex such as 0x1F." };
      const n = Number(t);
      if (n > 0xffffffff) return { error: "That is more than 4294967295." };
      return { value: { number: n } };
    }
    case 11: {
      const t = f.number.trim();
      if (!/^(0x[0-9a-f]{1,16}|[0-9]{1,20})$/i.test(t)) return { error: "Type a whole number from 0 to 18446744073709551615, or hex such as 0x1F." };
      const n = BigInt(t);
      if (n > 0xffffffffffffffffn) return { error: "That is more than 18446744073709551615." };
      return { value: { decimal: n.toString() } };
    }
    case 3: {
      const h = f.hex.replace(/\s+/g, "");
      if (!/^([0-9a-f]{2})*$/i.test(h)) return { error: "Bytes are pairs of hex digits, such as 0A FF 10." };
      if (h.length / 2 > 512 * 1024) return { error: "A value is at most 512 KiB." };
      let bin = "";
      for (let i = 0; i < h.length; i += 2) bin += String.fromCharCode(parseInt(h.slice(i, i + 2), 16));
      return { value: { base64: btoa(bin) } };
    }
  }
  return { error: "That type is not one the editor writes." };
}

/** The server's refusal codes of an item, in words. Nothing was changed unless the text says so. */
export function outcomeText(o: Pick<RegistryOutcome, "code" | "message">): string {
  if (o.message) return o.message;
  switch (o.code) {
    case "changed":
    case "restored":
      return "Done.";
    case "unchanged":
      return "Already as asked: nothing to change.";
    case "changed_since":
      return "It changed since you looked: read it again.";
    case "access_denied":
      return "Windows denied the change. Nothing was forced.";
    case "not_found":
      return "It is not there.";
    case "exists":
      return "It is already there.";
    case "refused":
      return "Refused by EasyRMM.";
    case "protected":
      return "This key is protected: it needs your second factor and the computer's name typed.";
    case "too_large":
      return "Too large to back up, so nothing was deleted.";
    case "skipped":
      return "Not made: the time ran out.";
    case "rolled_back":
      return "It was made, then put back because a later item was not made.";
  }
  return "The change was not made.";
}

/** A backup's or an outcome's data as a value, for showing before and after. */
export function rawValue(name: string, type: number, b64: string | undefined, size: number, masked: boolean | undefined): RegistryValue {
  const v: RegistryValue = { name, type, size, masked: masked || undefined };
  if (masked || b64 === undefined) return v;
  let raw = "";
  try {
    raw = atob(b64);
  } catch {
    return { ...v, noData: true };
  }
  const bytes = Uint8Array.from(raw, (c) => c.charCodeAt(0));
  const units: number[] = [];
  const at = (i: number) => bytes[i] ?? 0;
  for (let i = 0; i + 1 < bytes.length; i += 2) units.push(at(i) | (at(i + 1) << 8));
  const text = () => {
    const nul = units.indexOf(0);
    return String.fromCharCode(...(nul < 0 ? units : units.slice(0, nul)));
  };
  switch (type) {
    case 1:
    case 2:
      return { ...v, text: text() };
    case 7: {
      const items: string[] = [];
      let cur: number[] = [];
      for (const u of units) {
        if (u === 0) {
          if (cur.length) items.push(String.fromCharCode(...cur));
          cur = [];
        } else cur.push(u);
      }
      return { ...v, items };
    }
    case 4:
      if (bytes.length === 4) return { ...v, number: (at(0) | (at(1) << 8) | (at(2) << 16) | (at(3) << 24)) >>> 0 };
      break;
    case 11:
      if (bytes.length === 8) {
        let n = 0n;
        for (let i = 7; i >= 0; i--) n = (n << 8n) | BigInt(at(i));
        return { ...v, decimal: n.toString() };
      }
      break;
  }
  return { ...v, base64: b64 };
}
