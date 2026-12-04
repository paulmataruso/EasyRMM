import { describe, expect, it } from "vitest";
import { render, screen } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { attachmentSrc, classifyLink, Markdown, urlTransform } from "./Markdown";
import { Excerpt, searchable } from "./DocSearch";
import { diffLines } from "../../lib/lineDiff";

const ORIGIN = "https://rmm.test";

describe("which links a page may carry", () => {
  it("allows web and mail addresses, and the console's own paths", () => {
    for (const ok of ["https://example.com/a?b=c", "http://example.com", "mailto:help@example.com"]) expect(classifyLink(ok, ORIGIN)).toBe("external");
    for (const ok of ["/devices/d1", "/organizations/o1?tab=assets", "/"]) expect(classifyLink(ok, ORIGIN)).toBe("internal");
  });

  it("refuses what could run, reach another host or call the API", () => {
    for (const bad of [
      "javascript:alert(1)",
      "JaVaScRiPt:alert(1)",
      "data:text/html,<script>alert(1)</script>",
      "vbscript:x",
      "//evil.example/x",
      "/\\evil.example/x",
      "\\\\evil.example",
      "/api/v1/devices",
      "/api",
      "/%2e%2e/api/v1/x",
      "ftp://example.com",
      "file:///etc/passwd",
      "",
      "devices/d1",
    ]) {
      expect(classifyLink(bad, ORIGIN), bad).toBe("none");
    }
  });

  it("filters addresses through react-markdown's transform: only attachments for images", () => {
    expect(urlTransform("javascript:alert(1)", "href")).toBe("");
    expect(urlTransform("https://example.com", "href")).toBe("https://example.com");
    expect(urlTransform("https://example.com/x.png", "src")).toBe("");
    expect(urlTransform("attachment:0b9c1f3e-1111-4222-8333-444455556666", "src")).toBe("attachment:0b9c1f3e-1111-4222-8333-444455556666");
    expect(attachmentSrc("attachment:0B9C1F3E-1111-4222-8333-444455556666")).toBe("/api/v1/attachments/0b9c1f3e-1111-4222-8333-444455556666/preview");
    expect(attachmentSrc("attachment:../../x")).toBeNull();
  });
});

describe("showing a page", () => {
  const show = (source: string) =>
    render(
      <MemoryRouter>
        <Markdown source={source} />
      </MemoryRouter>,
    );

  it("shows HTML in a page as text, never as markup", () => {
    const { container } = show('Hello <script>alert(1)</script> <img src=x onerror="alert(2)"> <b>bold</b>');
    expect(container.querySelector("script")).toBeNull();
    expect(container.querySelector("b")).toBeNull();
    expect(container.querySelector("img")).toBeNull();
    expect(container.textContent).toContain("<script>alert(1)</script>");
  });

  it("opens web addresses in a new tab with rel=noopener noreferrer and drops unsafe ones to plain text", () => {
    const { container } = show("[site](https://example.com) and [bad](javascript:alert(1)) and [mail](mailto:a@example.com)");
    const site = screen.getByRole("link", { name: "site" });
    expect(site).toHaveAttribute("target", "_blank");
    expect(site).toHaveAttribute("rel", "noopener noreferrer");
    expect(screen.queryByRole("link", { name: "bad" })).not.toBeInTheDocument();
    expect(container.textContent).toContain("and bad and");
    expect(screen.getByRole("link", { name: "mail" })).toHaveAttribute("href", "mailto:a@example.com");
  });

  it("keeps the console's own paths inside the console", () => {
    show("[a device](/devices/d1)");
    const link = screen.getByRole("link", { name: "a device" });
    expect(link).toHaveAttribute("href", "/devices/d1");
    expect(link).not.toHaveAttribute("target");
  });

  it("shows only the page's own attachments as pictures", () => {
    const { container } = show("![rack](attachment:0b9c1f3e-1111-4222-8333-444455556666) ![track](https://tracker.example/p.gif)");
    const imgs = container.querySelectorAll("img");
    expect(imgs).toHaveLength(1);
    expect(imgs[0]).toHaveAttribute("src", "/api/v1/attachments/0b9c1f3e-1111-4222-8333-444455556666/preview");
    expect(container.textContent).toContain("track");
  });

  it("renders tables, task lists and strikethrough", () => {
    const { container } = show("| a | b |\n| - | - |\n| 1 | 2 |\n\n- [x] done\n\n~~gone~~");
    expect(container.querySelector("table")).not.toBeNull();
    expect(container.querySelector('input[type="checkbox"]')).not.toBeNull();
    expect(container.querySelector("del")).not.toBeNull();
  });
});

describe("search excerpts", () => {
  it("marks matches by the two control characters and parses nothing", () => {
    const { container } = render(<Excerpt text={"the \u0002firewall\u0003 is <b>on</b> \u0002rack\u0003"} />);
    expect([...container.querySelectorAll("mark")].map((m) => m.textContent)).toEqual(["firewall", "rack"]);
    expect(container.querySelector("b")).toBeNull();
    expect(container.textContent).toBe("the firewall is <b>on</b> rack");
  });

  it("reads a query as the server does", () => {
    expect(searchable("firewall vpn")).toBe(true);
    expect(searchable("fw")).toBe(false);
    expect(searchable("firewall ab")).toBe(false);
    expect(searchable("")).toBe(false);
    expect(searchable("a1b a2b a3b a4b a5b a6b a7b a8b a9b")).toBe(false);
  });
});

describe("line diff", () => {
  it("keeps unchanged lines in place and marks the rest", () => {
    expect(diffLines("a\nb\nc", "a\nx\nc")).toEqual([
      { kind: "same", text: "a" },
      { kind: "removed", text: "b" },
      { kind: "added", text: "x" },
      { kind: "same", text: "c" },
    ]);
    expect(diffLines("", "a")).toEqual([{ kind: "added", text: "a" }]);
    expect(diffLines("a", "")).toEqual([{ kind: "removed", text: "a" }]);
    expect(diffLines("a\nb", "a\nb")).toEqual([
      { kind: "same", text: "a" },
      { kind: "same", text: "b" },
    ]);
  });

  it("handles a long page", () => {
    const before = Array.from({ length: 3000 }, (_, i) => `line ${i}`).join("\n");
    const after = before.replace("line 1500", "changed");
    const d = diffLines(before, after);
    expect(d.filter((l) => l.kind !== "same")).toHaveLength(2);
  });
});
