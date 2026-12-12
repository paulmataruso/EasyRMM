import type { HyperVSection } from "./sections";
import type { VmAction, VmToolbarAction, VmView } from "./vmRegistry";

/**
 * What one Hyper-V work package adds to the tab (ADR-0099 section 9). Each package's `<area>/index.ts` exports one, `areas.ts` lists them,
 * and the registries (`sections.ts`, `vmRegistry.ts`) spread them: a package edits only its own folder.
 *
 * Two rules keep the imports from forming a cycle, because the registries import every area:
 *  - code inside an area imports `vmRegistry` and `sections` for types only (`import type`), never for a value;
 *  - an area's refusal sentences are in its own `refusals.ts`, which `refusals.ts` imports directly (dialogs import `refusalText`).
 * An area that fills a shared slot (a Settings card, a checkpoint menu entry) does it in its own `cards.ts` or `nodeActions.ts`, which the
 * slot's file imports directly for the same reason.
 */
export interface HyperVArea {
  /** Entries of a VM's menu (the row menu, the right-click menu and the detail's header). */
  vmActions: readonly VmAction[];
  /** Buttons of the VM list's toolbar. */
  toolbar: readonly VmToolbarAction[];
  /** Views of a VM's detail page. */
  views: readonly VmView[];
  /** Sections of the Hyper-V tab. */
  sections: readonly HyperVSection[];
}
