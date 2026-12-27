import { ACCESS_REFUSALS } from "./access/refusals";
import { CHECKPOINTS_REFUSALS } from "./checkpoints/refusals";
import { CLUSTER_REFUSALS } from "./cluster/refusals";
import { CORE_REFUSALS } from "./core/refusals";
import { CREATE_REFUSALS } from "./create/refusals";
import { GUARDIAN_REFUSALS } from "./guardian/refusals";
import { HOST_REFUSALS } from "./host/refusals";
import { HOSTOPS_REFUSALS } from "./hostops/refusals";
import { LIFECYCLE_REFUSALS } from "./lifecycle/refusals";
import { MIGRATE_REFUSALS } from "./migrate/refusals";
import { NETWORK_REFUSALS } from "./network/refusals";
import { REPLICA_REFUSALS } from "./replica/refusals";
import { SETTINGS_REFUSALS } from "./settings/refusals";
import { STORAGE_REFUSALS } from "./storage/refusals";
import { SAFETY_REFUSALS } from "./tasks/operations";
import { TRANSFER_REFUSALS } from "./transfer/refusals";
import { TRUST_REFUSALS } from "./trust/refusals";

// One line per area adds its own file here (ADR-0099 section 9); a Go test checks that every refusal code a script can
// print has a text in the joined table. The work packages' tables are imported directly, not through their index.ts, so that a dialog
// that imports refusalText does not form an import cycle with the registries.
const AREAS: Record<string, string>[] = [
  CORE_REFUSALS,
  LIFECYCLE_REFUSALS,
  HOSTOPS_REFUSALS,
  SAFETY_REFUSALS,
  ACCESS_REFUSALS,
  CREATE_REFUSALS,
  SETTINGS_REFUSALS,
  CHECKPOINTS_REFUSALS,
  STORAGE_REFUSALS,
  NETWORK_REFUSALS,
  TRANSFER_REFUSALS,
  HOST_REFUSALS,
  REPLICA_REFUSALS,
  TRUST_REFUSALS,
  GUARDIAN_REFUSALS,
  MIGRATE_REFUSALS,
  CLUSTER_REFUSALS,
];

export const HYPERV_REFUSALS: Record<string, string> = Object.assign({}, ...AREAS);

/** The sentence for a refusal: the table's, or the script's own message when the code is not known here. */
export function refusalText(f: { code: string; message: string }): string {
  return HYPERV_REFUSALS[f.code] ?? f.message;
}
