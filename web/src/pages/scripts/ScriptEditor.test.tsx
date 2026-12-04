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

  it("completes Python", async () => {
    const user = userEvent.setup();
    render(<Harness shell="python3" />);
    await user.type(box(), "import subproc{Tab}");
    expect(box().value).toBe("import subprocess");
  });

  it("completes a lone match with Tab once the list has been dismissed", async () => {
    const user = userEvent.setup();
    render(<Harness shell="bash" />);
    await user.type(box(), "systemc{Escape}{ArrowRight}{Tab}");
    expect(box().value).toBe("systemctl");
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();
  });

  it("indents with Tab when there is nothing to complete, and outdents with Shift+Tab", async () => {
    const user = userEvent.setup();
    render(<Harness shell="bash" />);
    await user.click(box());
    await user.keyboard("{Tab}x");
    expect(box().value).toBe("    x");
    await user.keyboard("{Shift>}{Tab}{/Shift}");
    expect(box().value).toBe("x");
  });

  it("indents a selection of lines", async () => {
    const user = userEvent.setup();
    render(<Harness shell="python3" />);
    await user.type(box(), "a{Enter}b");
    box().setSelectionRange(0, box().value.length);
    await user.keyboard("{Tab}");
    expect(box().value).toBe("    a\n    b");
  });

  it("extends several matches to what they share, then lists them on the next Tab", async () => {
    const user = userEvent.setup();
    render(<Harness shell="python3" />);
    await user.type(box(), "os.pa{Escape}{ArrowRight}{Tab}");
    expect(box().value).toBe("os.path.");
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();
    await user.keyboard("{ArrowRight}{Tab}");
    expect(await screen.findByRole("listbox")).toBeInTheDocument();
    expect(box().value).toBe("os.path.");
  });

  it("leaves the editor on Escape then Tab", async () => {
    const user = userEvent.setup();
    render(
      <>
        <Harness />
        <button>After</button>
      </>,
    );
    await user.click(box());
    await user.keyboard("{Escape}{Tab}");
    expect(screen.getByRole("button", { name: "After" })).toHaveFocus();
    expect(box().value).toBe("");
  });

  it("goes back to indenting after any other key follows Escape", async () => {
    const user = userEvent.setup();
    render(<Harness shell="bash" />);
    await user.click(box());
    await user.keyboard("{Escape}{Enter}{Tab}");
    expect(box().value).toBe("\n    ");
  });

  it("shows how to leave the editor", () => {
    render(<Harness />);
    expect(screen.getByText(/Escape and then Tab to leave/)).toBeInTheDocument();
  });
});
