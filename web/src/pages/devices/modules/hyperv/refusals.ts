import { ACCESS_REFUSALS } from "./access/refusals";
import { CORE_REFUSALS } from "./core/refusals";
import { HOSTOPS_REFUSALS } from "./hostops/refusals";
import { INSTALL_REFUSALS } from "./install/refusals";
import { LIFECYCLE_REFUSALS } from "./lifecycle/refusals";
import { SAFETY_REFUSALS } from "./tasks/operations";

// One line per area adds its own file here (ADR-0099 section 9); a Go test checks that every refusal code a script can
// print has a text in the joined table.
const AREAS: Record<string, string>[] = [CORE_REFUSALS, LIFECYCLE_REFUSALS, HOSTOPS_REFUSALS, SAFETY_REFUSALS, ACCESS_REFUSALS, INSTALL_REFUSALS];

export const HYPERV_REFUSALS: Record<string, string> = Object.assign({}, ...AREAS);

/** The sentence for a refusal: the table's, or the script's own message when the code is not known here. */
export function refusalText(f: { code: string; message: string }): string {
  return HYPERV_REFUSALS[f.code] ?? f.message;
}
