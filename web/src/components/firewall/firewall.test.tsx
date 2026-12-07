import { useState } from "react";
import { describe, expect, it } from "vitest";
import { screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { FirewallRule, LinuxFirewallRule } from "../../api/types";
import { baseRoutes, installFakeApi, ok, sessionView } from "../../test/fakeApi";
import { renderWithProviders } from "../../test/render";
import { libraryRules, LibraryPicker } from "./LibraryPicker";
import { BLANK_LINUX, LinuxRuleForm, linuxRuleFromLibrary, linuxRuleToSend, type LinuxHost } from "./LinuxRuleForm";
import type { WinHost } from "./ProgramPicker";
import { WindowsRuleForm } from "./WindowsRuleForm";
import { BLANK_WIN, winParams, winProblems, winValuesFrom, winValuesFromLibrary, type WinRuleValues } from "./windowsRule";

// The shared firewall forms: drop-downs from the computer, per-backend fields, edits by rule identity.

const HOST: WinHost = {
  programs: [
    { name: "Contoso Agent", publisher: "Contoso", version: "3.1", installLocation: "C:\\Program Files\\Contoso", executable: "C:\\Program Files\\Contoso\\agent.exe" },
    { name: "Folder Only", publisher: "", version: "", installLocation: "C:\\Tools\\Only", executable: "" },
  ],
  programsLoading: false,
  programFiles: async (folder) => ({ folder, truncated: false, files: [{ name: "only.exe", path: `${folder}\\only.exe`, size: 1 }] }),
  browse: async () => ({ path: "", parent: "", truncated: false, entries: [{ name: "C:", path: "C:\\", kind: "folder", size: 0 }] }),
};

function WinHarness({ initial = BLANK_WIN, host = HOST, spy }: { initial?: WinRuleValues; host?: WinHost; spy: (v: WinRuleValues) => void }) {
  const [v, setV] = useState(initial);
  return (
    <WindowsRuleForm
      values={v}
      onChange={(n) => {
        setV(n);
        spy(n);
      }}
      host={host}
      choices={{ services: [{ name: "Spooler", displayName: "Print Spooler", path: "" }], adapters: [{ name: "Ethernet0", description: "", status: "Up" }], truncated: false }}
    />
  );
}

const rule = (name: string, over: Partial<FirewallRule> = {}): FirewallRule => ({
  name, displayName: "Same name", description: "", group: "", direction: "Inbound", action: "Allow", enabled: true, profile: "Any",
  protocol: "TCP", localPort: "443", remotePort: "Any", program: "Any", remoteAddress: "Any", ...over,
});

describe("the Windows rule form", () => {
  it("offers the computer's installed programs, services and adapters as drop-downs", async () => {
    let last = BLANK_WIN;
    renderWithProviders(<WinHarness spy={(v) => (last = v)} />);
    await userEvent.selectOptions(screen.getByLabelText("Program"), "C:\\Program Files\\Contoso\\agent.exe");
    expect(last.program).toBe("C:\\Program Files\\Contoso\\agent.exe");
    await userEvent.selectOptions(screen.getByLabelText("Service"), "Spooler");
    expect(last.service).toBe("Spooler");
    await userEvent.selectOptions(screen.getByLabelText("Network adapter"), "Ethernet0");
    expect(last.interfaceAlias).toBe("Ethernet0");
    await userEvent.selectOptions(screen.getByLabelText("Protocol"), "UDP");
    expect(last.protocol).toBe("UDP");
  });

  it("lets a program that names no file be chosen from its folder, and says Store apps are not supported", async () => {
    let last = BLANK_WIN;
    renderWithProviders(<WinHarness spy={(v) => (last = v)} />);
    expect(screen.getByText(/Store \(packaged\) apps are not supported here/)).toBeInTheDocument();
    await userEvent.selectOptions(screen.getByLabelText("Program"), "folder:C:\\Tools\\Only");
    await userEvent.selectOptions(await screen.findByLabelText("Program file"), "C:\\Tools\\Only\\only.exe");
    expect(last.program).toBe("C:\\Tools\\Only\\only.exe");
  });

  it("browses the computer's disks for a program", async () => {
    let last = BLANK_WIN;
    renderWithProviders(<WinHarness spy={(v) => (last = v)} />);
    await userEvent.click(screen.getByRole("button", { name: "Browse on this computer…" }));
    const dlg = await screen.findByRole("dialog");
    expect(await within(dlg).findByText("C:")).toBeInTheDocument();
    expect(last.program).toBe("");
  });

  it("is a text box with no computer to ask (the Group Policy editor)", async () => {
    renderWithProviders(<WindowsRuleForm values={BLANK_WIN} onChange={() => {}} />);
    expect(screen.getByLabelText("Program").tagName).toBe("INPUT");
    expect(screen.getByLabelText("Service").tagName).toBe("INPUT");
  });

  it("shows the ICMP type only for ICMP and edge traversal only inbound", async () => {
    let last = BLANK_WIN;
    renderWithProviders(<WinHarness spy={(v) => (last = v)} />);
    expect(screen.queryByLabelText("ICMP type")).toBeNull();
    await userEvent.selectOptions(screen.getByLabelText("Protocol"), "ICMPv4");
    await userEvent.selectOptions(screen.getByLabelText("ICMP type"), "8");
    expect(last.icmpType).toBe("8");
    expect(screen.getByLabelText("Edge traversal")).toBeInTheDocument();
    await userEvent.selectOptions(screen.getByLabelText("Direction"), "Outbound");
    expect(screen.queryByLabelText("Edge traversal")).toBeNull();
  });

  it("adds a keyword chip to an address", async () => {
    let last = BLANK_WIN;
    renderWithProviders(<WinHarness spy={(v) => (last = v)} />);
    const group = screen.getByRole("group", { name: "Remote addresses: add or remove" });
    await userEvent.click(within(group).getByRole("button", { name: "LocalSubnet" }));
    expect(last.remoteAddress).toBe("LocalSubnet");
    await userEvent.click(within(group).getByRole("button", { name: "LocalSubnet" }));
    expect(last.remoteAddress).toBe("");
  });
});

describe("what a Windows edit sends", () => {
  it("names the rule by its Name, so two rules with one display name are told apart, and sends only what changed", () => {
    const a = rule("{AAA}", { localPort: "80" });
    const b = rule("{BBB}", { localPort: "8080" });
    const va = { ...winValuesFrom(a), localPort: "81" };
    expect(winParams(va, a)).toEqual({ ruleId: "{AAA}", displayName: "Same name", localPort: "81" });
    const vb = { ...winValuesFrom(b), enabled: false };
    expect(winParams(vb, b)).toEqual({ ruleId: "{BBB}", displayName: "Same name", enabled: false });
  });

  it("sends a description that was changed or cleared, and nothing for one that was left alone", () => {
    const r = rule("{D}", { description: "Old text" });
    expect(winParams(winValuesFrom(r), r)).toEqual({ ruleId: "{D}", displayName: "Same name" });
    expect(winParams({ ...winValuesFrom(r), description: "New text" }, r)).toMatchObject({ description: "New text" });
    expect(winParams({ ...winValuesFrom(r), description: "" }, r)).toMatchObject({ description: "" });
  });

  it("sends Any for a field that was cleared, and the new fields when set", () => {
    const r = rule("{X}", { localPort: "80", service: "Spooler" });
    const v = { ...winValuesFrom(r), localPort: "", service: "", interfaceType: "Wired", edgeTraversalPolicy: "Allow" };
    expect(winParams(v, r)).toEqual({ ruleId: "{X}", displayName: "Same name", localPort: "Any", service: "Any", interfaceType: "Wired", edgeTraversalPolicy: "Allow" });
  });

  it("refuses ports without TCP or UDP and an ICMP type without ICMP", () => {
    expect(winProblems({ ...BLANK_WIN, localPort: "22" })).toEqual(["Ports need the TCP or UDP protocol."]);
    expect(winProblems({ ...BLANK_WIN, protocol: "TCP", icmpType: "8" })).toEqual(["An ICMP type needs the ICMPv4 or ICMPv6 protocol."]);
    expect(winProblems({ ...BLANK_WIN, protocol: "TCP", localPort: "RPCEPMap" })).toEqual([]);
  });

  it("turns a library rule into an inbound rule of the form", () => {
    expect(winValuesFromLibrary("HTTPS", { protocol: "tcp", port: "443" })).toMatchObject({ displayName: "HTTPS (TCP 443)", protocol: "TCP", localPort: "443", direction: "Inbound" });
  });
});

const HOST_LINUX: LinuxHost = {
  zones: [{ name: "public", default: true, active: true }, { name: "dmz", default: false, active: false }],
  interfaces: [{ name: "eth0", state: "UP", addresses: ["10.0.0.5/24"] }],
  services: ["ssh", "http"],
  appProfiles: ["OpenSSH"],
  networks: ["10.0.0.5/24"],
};

function LinuxHarness({ backend, spy }: { backend: string; spy: (r: LinuxFirewallRule) => void }) {
  const [r, setR] = useState<LinuxFirewallRule>(BLANK_LINUX);
  return <LinuxRuleForm rule={r} backend={backend} host={HOST_LINUX} onChange={(n) => { setR(n); spy(n); }} />;
}

describe("the Linux rule form", () => {
  it("offers the computer's zones, services and has no direction on firewalld", async () => {
    let last = BLANK_LINUX;
    renderWithProviders(<LinuxHarness backend="firewalld" spy={(r) => (last = r)} />);
    expect(screen.queryByLabelText("Direction")).toBeNull();
    expect(screen.queryByLabelText("Interface")).toBeNull();
    await userEvent.selectOptions(screen.getByLabelText("Zone"), "dmz");
    expect(last.zone).toBe("dmz");
    expect(screen.getByRole("option", { name: "public (default)" })).toBeInTheDocument();
    await userEvent.selectOptions(screen.getByLabelText("Service"), "http");
    expect(last.service).toBe("http");
    // A service stands for its protocol and ports.
    expect(screen.queryByLabelText("Port")).toBeNull();
  });

  it("offers the computer's interfaces and limit on ufw, and no limit on nftables", async () => {
    let last = BLANK_LINUX;
    const { unmount } = renderWithProviders(<LinuxHarness backend="ufw" spy={(r) => (last = r)} />);
    expect(screen.getByRole("option", { name: /Limit/ })).toBeInTheDocument();
    await userEvent.selectOptions(screen.getByLabelText("Interface"), "eth0");
    expect(last.interface).toBe("eth0");
    expect(screen.getByLabelText("Application profile")).toBeInTheDocument();
    unmount();
    renderWithProviders(<LinuxHarness backend="nftables" spy={(r) => (last = r)} />);
    expect(screen.queryByRole("option", { name: /Limit/ })).toBeNull();
    expect(screen.queryByLabelText("Application profile")).toBeNull();
    await userEvent.selectOptions(screen.getByLabelText("Protocol"), "icmp");
    await userEvent.selectOptions(screen.getByLabelText("ICMP type"), "echo-request");
    expect(last.icmpType).toBe("echo-request");
    expect(screen.queryByLabelText("Port")).toBeNull();
  });

  it("sends only the fields the backend carries", () => {
    const full: LinuxFirewallRule = { ...BLANK_LINUX, port: "22", zone: "dmz", interface: "eth0", comment: "x", family: "ipv4" };
    expect(linuxRuleToSend(full, "firewalld")).toEqual({ action: "allow", direction: "in", protocol: "tcp", port: "22", zone: "dmz", family: "ipv4" });
    expect(linuxRuleToSend({ ...full, direction: "out" }, "nftables")).toEqual({ action: "allow", direction: "out", protocol: "tcp", port: "22", comment: "x", family: "ipv4", interface: "eth0" });
    expect(linuxRuleToSend({ ...BLANK_LINUX, service: "http", port: "80" }, "firewalld")).toEqual({ action: "allow", direction: "in", protocol: "any", service: "http" });
  });
});

describe("the library", () => {
  const LIB = [
    { id: "ssh", label: "SSH", description: "Remote shell.", platforms: ["linux", "windows"], rules: [{ protocol: "tcp", port: "22" }], scope: "any", resolve: "ssh_ports", firewalld: "ssh", ufw: "OpenSSH" },
    { id: "rdp", label: "Remote Desktop", description: "RDP.", platforms: ["windows"], rules: [{ protocol: "tcp", port: "3389" }, { protocol: "udp", port: "3389" }], scope: "management", resolve: "rdp_port" },
    { id: "dc", label: "Domain controller", description: "A DC.", platforms: ["windows"], rules: [], includes: ["ssh"], scope: "local" },
  ] as never[];

  it("puts the host's own ports in the SSH and Remote Desktop entries", () => {
    const [ssh, rdp, dc] = LIB as unknown as Parameters<typeof libraryRules>[0][];
    expect(libraryRules(ssh!, LIB as never, "linux", { ssh: ["2222", "22"] }).map((r) => r.port)).toEqual(["2222", "22"]);
    expect(libraryRules(ssh!, LIB as never, "linux").map((r) => r.port)).toEqual([]);
    expect(libraryRules(rdp!, LIB as never, "windows", { rdp: [] })).toEqual([]);
    expect(libraryRules(rdp!, LIB as never, "windows", { rdp: ["3390"] }).map((r) => `${r.protocol}${r.port}`)).toEqual(["tcp3390", "udp3390"]);
    expect(libraryRules(dc!, LIB as never, "windows", { ssh: ["22"] }).map((r) => r.port)).toEqual(["22"]);
    expect(libraryRules(dc!, LIB as never, "windows")).toEqual([]);
  });

  it("uses the firewalld service or ufw profile of an entry when the backend has one", () => {
    const [ssh] = LIB as unknown as { firewalld: string; ufw: string }[];
    expect(linuxRuleFromLibrary({ protocol: "tcp", port: "22" }, ssh!, "firewalld")).toMatchObject({ service: "ssh", protocol: "any" });
    expect(linuxRuleFromLibrary({ protocol: "tcp", port: "22" }, ssh!, "ufw")).toMatchObject({ service: "OpenSSH" });
    expect(linuxRuleFromLibrary({ protocol: "tcp", port: "22" }, ssh!, "nftables")).toMatchObject({ protocol: "tcp", port: "22" });
  });

  it("lists the platform's entries and hands the chosen one's rules back", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), "GET /firewall/library": ok({ items: LIB }) } as Parameters<typeof installFakeApi>[0]);
    let got: string[] = [];
    renderWithProviders(<LibraryPicker platform="linux" ports={{ ssh: ["2200"] }} onPick={(_e, rules) => (got = rules.map((r) => r.port ?? ""))} />);
    await screen.findByRole("option", { name: "SSH" });
    const select = screen.getByLabelText("Add from the library");
    await userEvent.selectOptions(select, "ssh");
    expect(got).toEqual(["2200"]);
    expect(screen.getByText("Remote shell.")).toBeInTheDocument();
  });

  it("cannot pick SSH or Remote Desktop until the computer has reported its ports", async () => {
    installFakeApi({ ...baseRoutes(sessionView()), "GET /firewall/library": ok({ items: LIB }) } as Parameters<typeof installFakeApi>[0]);
    renderWithProviders(<LibraryPicker platform="linux" onPick={() => undefined} />);
    expect(await screen.findByRole("option", { name: "SSH (port not reported yet)" })).toBeDisabled();
  });
});
