import type { ReactNode } from "react";
import { SideNav } from "./sideNavSlot";
import { Select, tabRuns, VerticalTabs, type TabDef } from "./ui";

/**
 * A page's sections in the column beside the main sidebar, the same on a device, an organization, a site and a group:
 * the page's name at the top, then its sections, one under another, under their group headings. Below lg the column is not shown and a picker
 * takes its place, under the same name as the list. Items keep the ids `tab-<id>` that the panels name in aria-labelledby.
 */
export function PageSections({
  title,
  status,
  tabs,
  active,
  onChange,
  label,
}: {
  title: string;
  /** The line under the name: what the page is, or its state. */
  status?: ReactNode;
  tabs: TabDef[];
  active: string;
  onChange: (id: string) => void;
  /** The accessible name of the list, such as "Contoso sections". */
  label: string;
}) {
  return (
    <>
      <SideNav>
        <div className="flex flex-col">
          <div className="flex h-14 shrink-0 flex-col justify-center border-b border-line px-4">
            <div className="truncate text-sm font-semibold" title={title}>
              {title}
            </div>
            {status && (
              <div className="mt-0.5 flex items-center gap-1.5 text-xs text-muted">
                {status}
              </div>
            )}
          </div>
          <div className="p-2">
            <VerticalTabs
              tabs={tabs}
              active={active}
              onChange={onChange}
              label={label}
            />
          </div>
        </div>
      </SideNav>
      <div className="mb-4 lg:hidden">
        <Select
          aria-label={label}
          value={active}
          onChange={(e) => onChange(e.target.value)}
        >
          {tabRuns(tabs).map((run) => {
            const options = run.tabs.map((t) => (
              <option key={t.id} value={t.id}>
                {t.label}
              </option>
            ));
            return run.group ? (
              <optgroup key={run.group} label={run.group}>
                {options}
              </optgroup>
            ) : (
              options
            );
          })}
        </Select>
      </div>
    </>
  );
}
