import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { Card } from "./ui";

describe("a collapsible card", () => {
  afterEach(() => {
    cleanup();
    window.localStorage.clear();
    vi.restoreAllMocks();
  });

  it("is a plain card unless asked, with no button in its title", () => {
    render(<Card title="Plain">body</Card>);
    expect(screen.queryByRole("button", { name: "Plain" })).toBeNull();
    expect(screen.getByText("body")).toBeInTheDocument();
  });

  it("folds its body away from a button that says whether it is open, and opens it again", async () => {
    render(<Card title="Backups" id="t.fold" collapsible>the list</Card>);
    const head = screen.getByRole("button", { name: "Backups" });
    expect(head).toHaveAttribute("aria-expanded", "true");
    await userEvent.click(head);
    expect(head).toHaveAttribute("aria-expanded", "false");
    expect(screen.queryByText("the list")).toBeNull();
    await userEvent.click(head);
    expect(screen.getByText("the list")).toBeInTheDocument();
  });

  it("starts folded with defaultCollapsed", () => {
    render(<Card title="Rules" id="t.default" collapsible defaultCollapsed>hidden at first</Card>);
    expect(screen.getByRole("button", { name: "Rules" })).toHaveAttribute("aria-expanded", "false");
    expect(screen.queryByText("hidden at first")).toBeNull();
  });

  it("remembers its state for its id, and each card has its own", async () => {
    const first = render(<Card title="One" id="t.one" collapsible>one body</Card>);
    await userEvent.click(screen.getByRole("button", { name: "One" }));
    first.unmount();
    render(
      <>
        <Card title="One" id="t.one" collapsible>one body</Card>
        <Card title="Two" id="t.two" collapsible>two body</Card>
      </>,
    );
    expect(screen.getByRole("button", { name: "One" })).toHaveAttribute("aria-expanded", "false");
    expect(screen.getByRole("button", { name: "Two" })).toHaveAttribute("aria-expanded", "true");
    expect(screen.getByText("two body")).toBeInTheDocument();
  });

  it("works when the browser's storage is not there", async () => {
    vi.spyOn(Storage.prototype, "getItem").mockImplementation(() => {
      throw new Error("blocked");
    });
    vi.spyOn(Storage.prototype, "setItem").mockImplementation(() => {
      throw new Error("blocked");
    });
    render(<Card title="Blocked" id="t.blocked" collapsible>body</Card>);
    await userEvent.click(screen.getByRole("button", { name: "Blocked" }));
    expect(screen.queryByText("body")).toBeNull();
  });

  it("keeps its actions beside the title, outside the folding button", async () => {
    render(<Card title="With actions" id="t.act" collapsible actions={<button type="button">Do it</button>}>body</Card>);
    await userEvent.click(screen.getByRole("button", { name: "With actions" }));
    expect(screen.getByRole("button", { name: "Do it" })).toBeInTheDocument();
  });
});
