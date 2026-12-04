import { fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { NESTED_STARTS, NestedEditor, xmlError, type Xml } from "./NestedXml";

describe("nested preference properties", () => {
  it("accepts the starting points the console offers", () => {
    for (const [kind, s] of Object.entries(NESTED_STARTS)) expect(xmlError(s.tree), kind).toBeUndefined();
  });

  it("refuses what the server refuses", () => {
    expect(xmlError([{ name: "a b" }])).toMatch(/not an element name/);
    expect(xmlError([{ name: "UserPassword", text: "x" }])).toMatch(/password/);
    expect(xmlError([{ name: "a", attrs: [{ name: "cpassword", value: "x" }] }])).toMatch(/password/);
    expect(xmlError([{ name: "a", text: "t", children: [{ name: "b" }] }])).toMatch(/only one/);
    let deep: Xml = { name: "a" };
    for (let i = 0; i < 12; i++) deep = { name: "a", children: [deep] };
    expect(xmlError([deep])).toMatch(/nested/);
    expect(xmlError(Array.from({ length: 401 }, () => ({ name: "x" })))).toMatch(/At most/);
  });

  it("starts a TaskV2 from the usual shape and sends the tree as edited", () => {
    const onChange = vi.fn();
    render(<NestedEditor kind="TaskV2" value={[]} onChange={onChange} />);
    fireEvent.click(screen.getByRole("button", { name: /Start with/ }));
    expect(onChange).toHaveBeenCalledWith(NESTED_STARTS["TaskV2"]!.tree);
  });
});
