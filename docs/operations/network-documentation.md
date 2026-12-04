# Network documentation

Each site can record its VLANs, subnets, assigned addresses and internet
connections, so a technician can see how a customer's network is laid out
without opening another tool. The design is in
[ADR-0066](../architecture/adr/0066-customer-documentation-and-assets.md#network-documentation).

Open the **Network** tab of an organization (all its sites, with a Site
column) or of one site. You need `doc.view` to read, and `doc.manage` at the
site to change. A person limited to some sites sees and changes those only.

## VLANs

A VLAN has a number from 1 to 4094, a name and notes. A number is used once
at a site; two sites can each have a VLAN 10. Deleting a VLAN keeps the
subnets that named it, without a VLAN.

## Subnets

A subnet is a network such as `192.168.10.0/24` (IPv4 or IPv6) at a site. It
records:

* the **name** and the **VLAN** it runs on;
* the **gateway**, which must be inside the subnet, and up to 8 **DNS
  servers**;
* how addresses are given: **static**, or **DHCP** with its range and its
  server. The server is an asset of the site, or a few words such as "the
  firewall".

The network must be written as its first address: `192.168.10.0/24`, not
`192.168.10.5/24`; EasyRMM tells you which to use. A site holds up to 1,000
subnets. The network of a subnet cannot be changed while an address assigned
in it would fall outside the new network.

### Managed devices in a subnet

Open a subnet's row (the arrow at its start) to see the managed devices of
the organization that report an address in it, with the interface, the
address, the gateway and DNS servers each reports. This comes from the last
inventory each device sent. Nothing is copied, so it never goes stale; a
device that has not reported lately shows what it last reported.

## Assigned addresses

Use **Assign an address** for what the inventory cannot see: a printer's
static address, a camera, a firewall's interface, or an address reserved in
DHCP. Each address belongs to a subnet and must be inside it, is used once
per subnet, and is held either by an asset or described in words. A site
holds up to 5,000.

## Internet connections

An asset of the kind **Internet connection** (made on the Assets tab) has
extra fields: the provider, circuit ID, account number, download and upload
speed, static addresses and when the contract ends. They are edited from the
Network tab. Support logins for a provider belong in a password manager;
EasyRMM keeps a reference to where one is, never the secret.

## Records and deletion

Each change is in the audit log with its type, its prefix length or field
names and the IDs involved, never the addresses, names or notes typed.
Deleting a site that holds network records asks you to confirm how many of
each there are.

DNS zones and records, and discovery by scanning, are not part of this
feature.
