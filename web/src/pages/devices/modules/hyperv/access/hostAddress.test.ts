import { describe, expect, it } from "vitest";
import { hostAddressChoices, hostAddressLabel } from "./hostAddress";

// Real-shaped lists: what console_info reports for a Hyper-V host (loopback and link-local already left out).
describe("the host address for the .rdp file", () => {
  it("prefers the default-route adapter over an internal switch (the HV1 case)", () => {
    const c = hostAddressChoices({
      addresses: ["10.77.0.1", "172.16.0.85", "fd12:3456::1"],
      addressNames: ["vEthernet (Internal)", "Ethernet", "Ethernet"],
      addressKinds: ["internal_switch", "physical", "physical"],
      defaultAddresses: ["172.16.0.85"],
    });
    expect(c.map((x) => x.address)).toEqual(["172.16.0.85", "fd12:3456::1", "10.77.0.1"]);
    expect(c[0]!.isDefault).toBe(true);
    expect(c[2]!.internal).toBe(true);
    expect(hostAddressLabel(c[2]!)).toContain("cannot reach");
  });

  it("puts the LAN IPv4 first for the list the HV1 host really reported (IPv6 first, then the internal switch)", () => {
    const c = hostAddressChoices({
      addresses: ["2602:f7e3:0:3:ba78:8463:a82d:b2e", "10.77.0.1", "172.16.0.85"],
      addressNames: ["Ethernet", "vEthernet (Internal)", "Ethernet"],
      addressKinds: ["physical", "internal_switch", "physical"],
      defaultAddresses: ["2602:f7e3:0:3:ba78:8463:a82d:b2e", "172.16.0.85"],
    });
    expect(c.map((x) => x.address)).toEqual(["172.16.0.85", "2602:f7e3:0:3:ba78:8463:a82d:b2e", "10.77.0.1"]);
  });

  it("puts another IPv4 address before the IPv6 address of the default-route adapter", () => {
    const c = hostAddressChoices({
      addresses: ["fd12:3456::1", "192.168.50.4", "192.168.50.9"],
      addressNames: ["Ethernet", "Ethernet 2", "Ethernet"],
      addressKinds: ["physical", "physical", "physical"],
      defaultAddresses: ["fd12:3456::1", "192.168.50.9"],
    });
    expect(c.map((x) => x.address)).toEqual(["192.168.50.9", "192.168.50.4", "fd12:3456::1"]);
  });

  it("takes the vEthernet of an external switch when it holds the default route", () => {
    const c = hostAddressChoices({
      addresses: ["192.168.1.9", "192.168.1.20"],
      addressNames: ["Ethernet 2", "vEthernet (External)"],
      addressKinds: ["physical", "external_switch"],
      defaultAddresses: ["192.168.1.20"],
    });
    expect(c[0]!.address).toBe("192.168.1.20");
    expect(c[0]!.internal).toBe(false);
  });

  it("puts a NAT switch's address last even when it is listed first", () => {
    const c = hostAddressChoices({
      addresses: ["172.29.64.1", "10.0.0.5"],
      addressNames: ["vEthernet (Default Switch)", "Ethernet"],
      addressKinds: ["internal_switch", "physical"],
      defaultAddresses: ["10.0.0.5"],
    });
    expect(c.map((x) => x.address)).toEqual(["10.0.0.5", "172.29.64.1"]);
  });

  it("with a plain NIC and no default route, offers the physical one before a switch", () => {
    const c = hostAddressChoices({
      addresses: ["10.77.0.1", "10.1.1.7"],
      addressNames: ["vEthernet (Internal)", "Ethernet"],
      addressKinds: ["internal_switch", "physical"],
    });
    expect(c[0]!.address).toBe("10.1.1.7");
  });

  it("keeps an older agent's order, and an empty or missing list is empty", () => {
    expect(hostAddressChoices({ addresses: ["10.0.0.9", "10.0.0.8"] }).map((x) => x.address)).toEqual(["10.0.0.9", "10.0.0.8"]);
    expect(hostAddressChoices(null)).toEqual([]);
    expect(hostAddressChoices({ addresses: [] })).toEqual([]);
    expect(hostAddressLabel({ address: "10.0.0.9", adapter: "", internal: false, isDefault: false })).toBe("10.0.0.9");
  });
});
