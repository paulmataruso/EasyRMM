import { enumText } from "../core/vmText";

/**
 * What a VM's checkpoint type means, from the CheckpointType enum (never the localized text). A Production checkpoint asks the guest to
 * save its data and keeps no memory; a Standard one keeps the running state, memory included.
 */
export function checkpointTypeText(type: string): string {
  switch (type) {
    case "production":
      return "Production checkpoints: the guest is asked to save its data (Volume Shadow Copy) and no memory is kept. If the guest cannot, Hyper-V makes a standard checkpoint.";
    case "production_only":
      return "Production checkpoints only: the guest is asked to save its data and no memory is kept. If the guest cannot, no checkpoint is made.";
    case "standard":
      return "Standard checkpoints: the running state, memory included, is kept.";
    case "disabled":
      return "Checkpoints are turned off for this virtual machine.";
    default:
      return enumText(type);
  }
}

/** The kind of one checkpoint, from the SnapshotType enum. */
export function snapshotTypeLabel(type: string): string {
  switch (type) {
    case "standard":
      return "Standard";
    case "recovery":
      return "Recovery";
    case "planned":
      return "Planned";
    case "replica":
    case "app_consistent_replica":
    case "synced_replica":
      return "Replica";
    default:
      return enumText(type);
  }
}

/** Replica checkpoints belong to Replica: they cannot be changed here. */
export const isReplica = (type: string) => type === "replica" || type === "app_consistent_replica" || type === "synced_replica";

/** A recovery checkpoint was made by a backup product, which may need it. */
export const RECOVERY_WARNING = "This is a recovery checkpoint, which a backup product made. The product may need it; check before you go on.";

/** The default name of a new checkpoint: "EasyRMM 2026-12-12 10-30". Hyper-V's own default holds colons, which a new name here may not. */
export function defaultCheckpointName(now: Date = new Date()): string {
  const p = (n: number) => String(n).padStart(2, "0");
  return `EasyRMM ${now.getFullYear()}-${p(now.getMonth() + 1)}-${p(now.getDate())} ${p(now.getHours())}-${p(now.getMinutes())}`;
}
