import { render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { describe, expect, it } from "vitest";
import type { Shell } from "../../api/types";
import { ScriptEditor } from "./ScriptEditor";

function Harness({ shell = "powershell" }: { shell?: Shell }) {
  const [v, setV] = useState("");
  return <ScriptEditor aria-label="Body" shell={shell} value={v} onValueChange={setV} />;
}

const box = () => screen.getByLabelText("Body") as HTMLTextAreaElement;

describe("ScriptEditor", () => {
  it("renders a textarea with no list", () => {
    render(<Harness />);
    expect(box().tagName).toBe("TEXTAREA");
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();
  });

  it("shows completions with their kind while typing", async () => {
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(box(), "Get-Pro");
    expect(await screen.findByRole("option", { name: /Get-Process/ })).toBeInTheDocument();
    expect(screen.getAllByLabelText("Command").length).toBeGreaterThan(0);
  });

  it("accepts with Tab and keeps the caret after the word", async () => {
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(box(), "Get-Proc{Tab}");
    expect(box().value).toBe("Get-Process");
    expect(box().selectionStart).toBe(11);
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();
  });

  it("expands a snippet", async () => {
    const user = userEvent.setup();
    render(<Harness shell="bash" />);
    await user.type(box(), "ifro{Tab}");
    expect(box().value).toContain('if [ "$(id -u)" -ne 0 ]; then');
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();
  });

  it("moves with the arrow keys", async () => {
    const user = userEvent.setup();
    render(<Harness shell="bash" />);
    await user.type(box(), "$HO{ArrowDown}{Tab}");
    expect(box().value).toBe("$HOSTNAME");
  });

  it("dismisses with Escape", async () => {
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(box(), "Get-Pro{Escape}");
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();
    expect(box().value).toBe("Get-Pro");
  });

  it("opens on Ctrl+Space", async () => {
    const user = userEvent.setup();
    render(<Harness shell="cmd" />);
    await user.click(box());
    await user.keyboard("{Control>} {/Control}");
    expect(await screen.findByRole("listbox")).toBeInTheDocument();
  });

  it("accepts a clicked option", async () => {
    const user = userEvent.setup();
    render(<Harness shell="bash" />);
    await user.type(box(), "systemc");
    await user.click(await screen.findByRole("option", { name: /systemctl/ }));
    expect(box().value).toBe("systemctl");
  });

  it("offers nothing for python3", async () => {
    const user = userEvent.setup();
    render(<Harness shell="python3" />);
    await user.type(box(), "print");
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();
  });
});
