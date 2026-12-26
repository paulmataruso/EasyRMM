import { afterEach, describe, expect, it, vi } from "vitest";
import { act, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { baseRoutes, fail, installFakeApi, ok, sessionView, type FakeHandler, type FakeReply } from "../../test/fakeApi";
import { renderApp } from "../../test/render";
import { settingsParts } from "../../nav/SectionNav";
import { FOLLOW_EVERY_MS } from "./ServerLogTab";

// Settings > Server log (ADR-0124).

const line = (id: string, over: object = {}) => ({ id, at: "2026-12-20T10:00:00Z", level: "info", message: `line ${id}`, attrs: {}, ...over });
const page = (items: object[], over: object = {}) => ({ items, retentionDays: 14, maxLines: 1_000_000, dropped: { count: 0 }, ...over });

function start(log: FakeHandler | FakeReply, path = "/settings?tab=server-log") {
  const api = installFakeApi({ ...baseRoutes(sessionView()), "GET /organizations": ok({ items: [] }), "GET /server-log": log });
  renderApp(path);
  const asked = () => api.calls.filter((c) => c.path === "/server-log").map((c) => c.query);
  return { asked };
}

afterEach(() => vi.useRealTimers());

describe("Server log", () => {
  it("is a part of Settings for super administrators only", () => {
    const can = () => true;
    expect(settingsParts(can, true).map((p) => p.id)).toContain("server-log");
    expect(settingsParts(can, false).map((p) => p.id)).not.toContain("server-log");
  });

  it("shows lines, hides routine requests by default, and follows one request", async () => {
    const user = userEvent.setup();
    const { asked } = start(
      ok(
        page(
          [
            line("3", { level: "error", message: "patching engine unreachable", attrs: { error: "refused" } }),
            line("2", { level: "warn", message: "http request", method: "GET", path: "/api/v1/x", status: 404, durationMs: 12, requestId: "abc123" }),
          ],
          { next: "2" },
        ),
      ),
    );
    const table = await screen.findByRole("table");
    expect(within(table).getByText("patching engine unreachable")).toBeInTheDocument();
    expect(within(table).getByText("Error")).toBeInTheDocument();
    expect(within(table).getByText("Warning")).toBeInTheDocument();
    expect(within(table).getByText("404 in 12 ms")).toBeInTheDocument();
    expect(within(table).getByText(/"error": "refused"/)).toBeInTheDocument();
    expect(screen.getByText("Lines are kept 14 days, at most 1,000,000 of them.")).toBeInTheDocument();
    expect(screen.queryByText("Some lines are missing")).not.toBeInTheDocument();
    expect(asked().at(-1)?.get("routine")).toBe("hide");
    expect(asked().at(-1)?.get("level")).toBe("all");

    await user.click(screen.getByLabelText("Hide routine web requests"));
    await waitFor(() => expect(asked().at(-1)?.get("routine")).toBe("show"));
    await user.click(screen.getByLabelText("Hide routine web requests"));
    await user.selectOptions(screen.getByLabelText("Level"), "errors");
    await waitFor(() => expect(asked().at(-1)?.get("level")).toBe("errors"));

    await user.click(screen.getByRole("button", { name: "abc123" }));
    await waitFor(() => expect(asked().at(-1)?.get("requestId")).toBe("abc123"));
    expect(asked().at(-1)?.get("routine")).toBe("show");
    expect(asked().at(-1)?.get("level")).toBe("all");
    await user.click(screen.getByRole("button", { name: "Show all requests" }));
    await waitFor(() => expect(asked().at(-1)?.get("requestId")).toBeNull());

    await user.click(screen.getByRole("button", { name: "Older lines" }));
    await waitFor(() => expect(asked().at(-1)?.get("before")).toBe("2"));
    expect(screen.getByLabelText("Follow")).toBeDisabled();
    await user.click(screen.getByRole("button", { name: "Newest" }));
    await waitFor(() => expect(screen.getByLabelText("Follow")).toBeEnabled());
    await user.click(screen.getByRole("button", { name: "Clear filters" }));
    await waitFor(() => expect(screen.getByLabelText("Level")).toHaveValue("all"));
  });

  it("asks for new lines while following", async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const { asked } = start(ok(page([line("1")])), "/settings?tab=server-log&from=2026-12-20T09:00&to=nonsense&q=engine");
    await screen.findByRole("table");
    expect(asked()[0]?.get("from")).toBe(new Date("2026-12-20T09:00").toISOString());
    expect(asked()[0]?.get("to")).toBeNull();
    expect(asked()[0]?.get("q")).toBe("engine");
    const before = asked().length;
    await user.click(screen.getByLabelText("Follow"));
    await act(() => vi.advanceTimersByTimeAsync(FOLLOW_EVERY_MS * 2 + 100));
    expect(asked().length).toBeGreaterThanOrEqual(before + 2);
  });

  it("says how many lines were not stored", async () => {
    start(ok(page([], { dropped: { count: 3, since: "2026-12-20T08:00:00Z" } })));
    expect(await screen.findByText("Some lines are missing")).toBeInTheDocument();
    expect(screen.getByText(/3 lines have not been stored since/)).toBeInTheDocument();
    expect(screen.getByText("Nothing but routine web requests")).toBeInTheDocument();
  });

  it("shows why it could not load", async () => {
    start(fail(500, "internal", "Something went wrong."));
    expect(await screen.findByText("Something went wrong.")).toBeInTheDocument();
  });
});
