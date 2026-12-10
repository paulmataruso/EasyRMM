import { describe, expect, it, vi } from "vitest";
import { render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { MemoryRouter } from "react-router";
import { MenuButton } from "./Menu";

// A split button: the main button does the default thing at once, and the arrow beside it holds the other ways.

function setup(extra: Partial<Parameters<typeof MenuButton>[0]> = {}) {
  const onMain = vi.fn();
  const onOther = vi.fn();
  render(
    <MemoryRouter>
      <MenuButton label="Open Terminal" onMain={onMain} items={[{ id: "tab", label: "Open in this tab", to: "/tab" }, { id: "other", label: "Another way", onSelect: onOther }]} {...extra}>
        Terminal
      </MenuButton>
    </MemoryRouter>,
  );
  return { onMain, onOther };
}

describe("the split MenuButton", () => {
  it("runs the main action with one click and opens no menu", async () => {
    const { onMain } = setup();
    await userEvent.click(screen.getByRole("button", { name: "Terminal" }));
    expect(onMain).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole("menu")).toBeNull();
  });

  it("opens the other ways from the arrow, which is a menu button of its own", async () => {
    const { onMain, onOther } = setup();
    const arrow = screen.getByRole("button", { name: "Open Terminal: other ways" });
    expect(arrow).toHaveAttribute("aria-haspopup", "menu");
    await userEvent.click(arrow);
    const menu = screen.getByRole("menu", { name: "Open Terminal" });
    expect(within(menu).getByRole("menuitem", { name: "Open in this tab" })).toHaveFocus();
    await userEvent.keyboard("{ArrowDown}");
    expect(within(menu).getByRole("menuitem", { name: "Another way" })).toHaveFocus();
    await userEvent.keyboard("{Enter}");
    expect(onOther).toHaveBeenCalledTimes(1);
    expect(onMain).not.toHaveBeenCalled();
    expect(screen.queryByRole("menu")).toBeNull();
  });

  it("disables only the main action, and the arrow only when there is no other way", async () => {
    const { onMain } = setup({ mainDisabled: true, mainTitle: "The device is offline." });
    expect(screen.getByRole("button", { name: "Terminal" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Terminal" })).toHaveAttribute("title", "The device is offline.");
    expect(screen.getByRole("button", { name: "Open Terminal: other ways" })).toBeEnabled();
    expect(onMain).not.toHaveBeenCalled();
  });

  it("is the plain menu button when no main action is given", async () => {
    render(
      <MemoryRouter>
        <MenuButton label="Open Files" items={[{ id: "a", label: "A", onSelect: () => undefined }]}>
          Files
        </MenuButton>
      </MemoryRouter>,
    );
    await userEvent.click(screen.getByRole("button", { name: "Files" }));
    expect(screen.getByRole("menu", { name: "Open Files" })).toBeInTheDocument();
  });
});
