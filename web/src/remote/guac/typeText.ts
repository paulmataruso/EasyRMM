import { LIMITS } from "../../pages/devices/modules/hyperv/access/contract.gen";

export const TYPE_TEXT_LIMIT = LIMITS.typeTextCharacters;

/** X11 keysyms for the characters that are not printable. */
const SPECIAL: Record<string, number> = { "\n": 0xff0d, "\t": 0xff09 };

/**
 * The key presses that type `text` in the virtual machine: one press and release per character, so nothing goes through a
 * clipboard channel. Line breaks become Enter (a CR LF pair counts as one). Returns the keysyms in order.
 */
export function keysymsFor(text: string): number[] {
  const out: number[] = [];
  for (const ch of Array.from(text.replace(/\r\n?/g, "\n"))) {
    const special = SPECIAL[ch];
    if (special !== undefined) {
      out.push(special);
      continue;
    }
    const cp = ch.codePointAt(0) ?? 0;
    if (cp < 0x20 || cp === 0x7f) continue; // other control characters are not typed
    out.push(cp < 0x100 ? cp : 0x01000000 | cp);
  }
  return out;
}

/** How many characters of `text` count against the limit. */
export function textLength(text: string): number {
  return Array.from(text).length;
}
