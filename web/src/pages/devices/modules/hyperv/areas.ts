import type { HyperVArea } from "./area";
import { CHECKPOINTS_AREA } from "./checkpoints";
import { CLUSTER_AREA } from "./cluster";
import { CREATE_AREA } from "./create";
import { HOST_AREA } from "./host";
import { MIGRATE_AREA } from "./migrate";
import { NETWORK_AREA } from "./network";
import { REPLICA_AREA } from "./replica";
import { SETTINGS_AREA } from "./settings";
import { STORAGE_AREA } from "./storage";
import { TRANSFER_AREA } from "./transfer";

// The work packages that add to the Hyper-V tab, in the order their sections and views appear. A VM menu entry is placed by its own `order`.
export const HYPERV_AREAS: readonly HyperVArea[] = [CREATE_AREA, SETTINGS_AREA, CHECKPOINTS_AREA, STORAGE_AREA, NETWORK_AREA, TRANSFER_AREA, MIGRATE_AREA, REPLICA_AREA, CLUSTER_AREA, HOST_AREA];
