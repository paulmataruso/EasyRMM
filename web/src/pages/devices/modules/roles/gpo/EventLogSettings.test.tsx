import { describe, expect, it, vi } from "vitest";
import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Device } from "../../../../../api/types";
import type { SecurityModel, SecuritySetting } from "./editing";
import type { Gpo } from "./types";
import { failureText } from "../../winmod";

const MODEL = vi.hoisted(() => ({ current: null as unknown }));

vi.mock("./SecurityPanel", () => ({
  useEditModel: () => ({ read: { data: { data: {}, finishedAt: "t1", failure: null }, error: null }, model: { data: MODEL.current, error: null } }),
}));
vi.mock("./EditChangeDialog", () => ({
  EditChangeDialog: ({ request, title }: { request: unknown; title: string }) => <pre data-testid="plan" aria-label={title}>{JSON.stringify(request)}</pre>,
}));

import { EventLogSettings, logForm, logOps, logProblems } from "./EventLogSettings";

const s = (id: string, value: number | null): SecuritySetting => ({ id, group: "Event log", label: id, kind: "int", value, present: value !== null });
const model = (settings: SecuritySetting[]): SecurityModel => ({ versions: { computer: 1, user: 0 } as never, hasFile: true, settings, groups: [], services: [], permissions: [], wellKnown: [] });
const GPO = { id: "11111111-1111-1111-1111-111111111111", name: "Test" } as Gpo;
const DEV = { id: "d1" } as Device;

describe("event log form logic", () => {
  it("reads a log's form from the settings", () => {
    const f = logForm([s("EventLogSecurityMaximumLogSize", 196608), s("EventLogSecurityRetention", 1), s("EventLogSecurityRetentionDays", 30)], "Security");
    expect(f).toEqual({ size: "196608", method: "1", days: "30", guest: "" });
  });
  it("checks the size and the days", () => {
    expect(logProblems({ size: "100", method: "", days: "", guest: "" }).size).toMatch(/multiple of 64/);
    expect(logProblems({ size: "0", method: "", days: "", guest: "" }).size).toMatch(/From 64/);
    expect(logProblems({ size: "abc", method: "", days: "", guest: "" }).size).toMatch(/whole number/);
    expect(logProblems({ size: "1024", method: "", days: "", guest: "" })).toEqual({});
    expect(logProblems({ size: "", method: "1", days: "", guest: "" }).days).toMatch(/whole number/);
    expect(logProblems({ size: "", method: "1", days: "400", guest: "" }).days).toMatch(/1 to 365/);
    expect(logProblems({ size: "", method: "0", days: "", guest: "" })).toEqual({});
  });
  it("sends only what changed, and removes what was emptied", () => {
    const settings = [s("EventLogSystemMaximumLogSize", 1024), s("EventLogSystemRetention", 0)];
    expect(logOps(settings, "System", { size: "2048", method: "", days: "", guest: "1" })).toEqual([
      { id: "EventLogSystemMaximumLogSize", value: 2048 },
      { id: "EventLogSystemRetention", remove: true },
      { id: "EventLogSystemRestrictGuest", value: 1 },
    ]);
    expect(logOps(settings, "System", { size: "1024", method: "0", days: "", guest: "" })).toEqual([]);
  });
});

describe("EventLogSettings", () => {
  it("shows the three logs and sends a reviewed security edit", async () => {
    MODEL.current = model([s("EventLogSystemMaximumLogSize", 1024)]);
    render(<EventLogSettings device={DEV} gpo={GPO} canEdit />);
    for (const name of ["System log", "Security log", "Application log"]) expect(screen.getByText(name)).toBeInTheDocument();
    const sizes = screen.getAllByLabelText("Maximum size (KB)");
    expect(sizes).toHaveLength(3);
    expect((sizes[0] as HTMLElement)).toHaveValue("1024");
    const saves = screen.getAllByRole("button", { name: /Review and save/ });
    expect((saves[1] as HTMLElement)).toBeDisabled();
    await userEvent.clear((sizes[1] as HTMLElement));
    await userEvent.type((sizes[1] as HTMLElement), "100");
    expect(screen.getByText("A multiple of 64 KB.")).toBeInTheDocument();
    expect((saves[1] as HTMLElement)).toBeDisabled();
    await userEvent.clear((sizes[1] as HTMLElement));
    await userEvent.type((sizes[1] as HTMLElement), "196608");
    await userEvent.click((saves[1] as HTMLElement) as HTMLElement);
    const plan = screen.getByTestId("plan");
    expect(JSON.parse(plan.textContent ?? "")).toEqual({ gpoId: GPO.id, area: "security", security: { settings: [{ id: "EventLogSecurityMaximumLogSize", value: 196608 }] } });
  });
  it("asks for the days when the method is by age", async () => {
    MODEL.current = model([]);
    render(<EventLogSettings device={DEV} gpo={GPO} canEdit />);
    expect(screen.queryByLabelText("Keep events for (days)")).toBeNull();
    await userEvent.selectOptions(screen.getAllByLabelText("Retention method")[0] as HTMLElement, "1");
    expect(screen.getByLabelText("Keep events for (days)")).toBeInTheDocument();
    expect((screen.getAllByRole("button", { name: /Review and save/ })[0] as HTMLElement)).toBeDisabled();
    await userEvent.type(screen.getByLabelText("Keep events for (days)"), "30");
    expect((screen.getAllByRole("button", { name: /Review and save/ })[0] as HTMLElement)).toBeEnabled();
  });
  it("has no save without edit rights", () => {
    MODEL.current = model([]);
    render(<EventLogSettings device={DEV} gpo={GPO} canEdit={false} />);
    expect(screen.queryByRole("button", { name: /Review and save/ })).toBeNull();
  });
});

describe("failureText", () => {
  it("shows the message of the path codes, and a fallback when it is empty", () => {
    expect(failureText({ code: "templates_missing", message: "This controller has no PolicyDefinitions folder at C:\\Windows\\PolicyDefinitions." })).toContain("C:\\Windows\\PolicyDefinitions");
    expect(failureText({ code: "path_missing", message: "A folder or file the action needs is not there. Cause: x" })).toContain("Cause: x");
    expect(failureText({ code: "path_missing", message: " " })).toMatch(/folder or file/);
    expect(failureText({ code: "templates_missing", message: "" })).toMatch(/PolicyDefinitions/);
    expect(failureText({ code: "not_found", message: "The domain has no such GPO or container. Cause: no GPO" })).toContain("Cause: no GPO");
  });
});
