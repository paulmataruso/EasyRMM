import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { useState } from "react";
import { describe, expect, it } from "vitest";
import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { PackageSearchResponse, PackageSearchSource } from "../api/types";
import { fail, installFakeApi, ok } from "../test/fakeApi";
import { PackageIdPicker } from "./PackageIdPicker";

const SEVEN: PackageSearchResponse = {
  results: [
    { id: "7zip", name: "7-Zip", version: "24.09", publisher: "Igor Pavlov", summary: "File archiver", source: "choco" },
    { id: "7zip.install", name: "7-Zip (Install)", version: "24.09", publisher: "Igor Pavlov", summary: "", source: "choco" },
  ],
  via: "index",
  truncated: false,
  disabled: false,
  note: "",
};
const ROUTE = "GET /software/package-search";

function Harness({ source = "choco", deviceId }: { source?: PackageSearchSource; deviceId?: string }) {
  const [v, setV] = useState("");
  return (
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <PackageIdPicker source={source} value={v} onChange={setV} deviceId={deviceId} />
      <output data-testid="v">{v}</output>
    </QueryClientProvider>
  );
}

describe("PackageIdPicker", () => {
  it("waits for two characters and a pause, then sends one request for a burst", async () => {
    const api = installFakeApi({ [ROUTE]: ok(SEVEN) });
    const user = userEvent.setup();
    render(<Harness />);
    const box = screen.getByRole("combobox", { name: /Package ID/ });
    await user.type(box, "7");
    await new Promise((r) => setTimeout(r, 450));
    expect(api.callsTo(ROUTE)).toHaveLength(0);
    await user.type(box, "zip");
    expect(await screen.findByRole("option", { name: /7-Zip \(Install\)/ })).toBeInTheDocument();
    expect(api.callsTo(ROUTE)).toHaveLength(1);
    expect(api.call(ROUTE).query.get("q")).toBe("7zip");
    expect(screen.getAllByText("Igor Pavlov")).toHaveLength(2);
  });

  it("picks with the keyboard, and keeps a typed value that is not listed", async () => {
    installFakeApi({ [ROUTE]: ok(SEVEN) });
    const user = userEvent.setup();
    render(<Harness />);
    const box = screen.getByRole("combobox", { name: /Package ID/ });
    await user.type(box, "7zip");
    await screen.findAllByRole("option");
    expect(box).toHaveAttribute("aria-expanded", "true");
    await user.keyboard("{ArrowDown}{ArrowDown}");
    expect(box.getAttribute("aria-activedescendant")).toBe(screen.getAllByRole("option")[1]?.id);
    await user.keyboard("{Enter}");
    expect(screen.getByTestId("v")).toHaveTextContent("7zip.install");
    expect(box).toHaveAttribute("aria-expanded", "false");
    await user.clear(box);
    await user.type(box, "my-private-tool");
    await user.keyboard("{Escape}");
    expect(screen.getByTestId("v")).toHaveTextContent("my-private-tool");
  });

  it("says when the index was loaded and loads it again on request", async () => {
    const at = new Date(Date.now() - 3 * 3600_000).toISOString();
    const api = installFakeApi({
      [ROUTE]: ok({ ...SEVEN, indexedAt: at, release: "all" }),
      "POST /software/package-index/refresh": { status: 202, body: { started: true } },
      "GET /software/package-index": ok({ enabled: true, refreshing: true, indexes: [] }),
    });
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(screen.getByRole("combobox"), "7zip");
    expect(await screen.findByText(/Package index from 3 hours ago\./)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Refresh index" }));
    expect(await screen.findByText(/Refreshing the package index/)).toBeInTheDocument();
    expect(api.callsTo("POST /software/package-index/refresh")).toHaveLength(1);
    expect(screen.getByRole("button", { name: "Refresh index" })).toBeDisabled();
  });

  it("shows the server's sentence when the refresh is refused", async () => {
    installFakeApi({
      [ROUTE]: ok({ ...SEVEN, indexedAt: new Date().toISOString() }),
      "POST /software/package-index/refresh": fail(409, "refresh_running", "The package index is already being refreshed."),
    });
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(screen.getByRole("combobox"), "7zip");
    await user.click(await screen.findByRole("button", { name: "Refresh index" }));
    expect(await screen.findByRole("alert")).toHaveTextContent("The package index is already being refreshed.");
    expect(screen.getByRole("button", { name: "Refresh index" })).toBeEnabled();
  });

  it("names the computer being worked on only to pick its OS release, and shows no freshness for a search on a computer", async () => {
    const api = installFakeApi({ [ROUTE]: ok({ ...SEVEN, via: "device", deviceName: "web01" }) });
    const user = userEvent.setup();
    render(<Harness source="apt" deviceId="d1" />);
    await user.type(screen.getByRole("combobox"), "curl");
    await screen.findAllByRole("option");
    const q = api.call(ROUTE).query;
    expect(q.get("deviceId")).toBe("d1");
    expect(q.get("via")).toBeNull();
    expect(screen.queryByRole("button", { name: "Refresh index" })).not.toBeInTheDocument();
  });

  it("says when nothing matches", async () => {
    installFakeApi({ [ROUTE]: ok({ ...SEVEN, results: [] }) });
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(screen.getByRole("combobox"), "zzzz");
    expect(await screen.findByText(/No packages for “zzzz”/)).toBeInTheDocument();
  });

  it("names the computer that answered, and shows no empty publisher or version", async () => {
    installFakeApi({
      [ROUTE]: ok({
        results: [{ id: "curl", name: "curl", version: "", publisher: "", summary: "transfer tool", source: "apt" }],
        via: "device",
        deviceId: "d1",
        deviceName: "web01",
        truncated: false,
        disabled: false,
        note: "",
      } satisfies PackageSearchResponse),
    });
    const user = userEvent.setup();
    render(<Harness source="apt" />);
    await user.type(screen.getByRole("combobox"), "curl");
    expect(await screen.findByRole("option", { name: /curl/ })).toBeInTheDocument();
    expect(screen.getByText(/Results from web01's repositories\./)).toBeInTheDocument();
  });

  it("says when lookups are turned off", async () => {
    installFakeApi({ [ROUTE]: ok({ ...SEVEN, results: [], disabled: true, note: "Lookups are turned off." }) });
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(screen.getByRole("combobox"), "7zip");
    expect(await screen.findByText("Lookups are turned off.")).toBeInTheDocument();
  });

  it("shows the server's sentence on a refusal and offers a search on a computer", async () => {
    installFakeApi({ [ROUTE]: fail(422, "invalid", "Searching this source needs a computer.") });
    const user = userEvent.setup();
    render(<Harness source="apt" />);
    await user.type(screen.getByRole("combobox"), "jq");
    expect(await screen.findByText(/Searching this source needs a computer\. You can still type/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Search on a computer" })).toBeInTheDocument();
  });

  it("shows Searching… while a request is out", async () => {
    installFakeApi({ [ROUTE]: () => new Promise(() => {}) });
    const user = userEvent.setup();
    render(<Harness />);
    await user.type(screen.getByRole("combobox"), "7zip");
    await waitFor(() => expect(screen.getByText("Searching…")).toBeInTheDocument());
  });
});

// One picker everywhere (ADR-0106): a plain text field named Package or Package ID must not come back.
describe("no plain Package ID field", () => {
  function sources(dir: string): string[] {
    return readdirSync(dir).flatMap((n) => {
      const p = join(dir, n);
      if (statSync(p).isDirectory()) return sources(p);
      return /\.tsx$/.test(n) && !/\.test\.tsx$/.test(n) ? [p] : [];
    });
  }
  it("finds no TextField labelled Package or Package ID", () => {
    const bad = sources(join(__dirname, "..")).filter((f) => /<TextField[^>]*\blabel="Package( ID)?"/s.test(readFileSync(f, "utf8")));
    expect(bad).toEqual([]);
  });
});
