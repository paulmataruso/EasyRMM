# Firewall rules in the console

Open a computer, then its **Firewall** tab. This page covers the rules: adding, changing and removing them, on Windows and on
Linux. Decisions are in [ADR-0089](../architecture/adr/0089-windows-firewall-management.md),
[ADR-0090](../architecture/adr/0090-linux-firewall-management.md) and
[ADR-0101](../architecture/adr/0101-firewall-library-editing-and-inbound-policy.md).

You need `device.harden` on Linux and `device.configure` on Windows to change a rule. Anyone who can see the computer can read the list.

## The rule list

Every rule row has one menu: right-click the row, or use the "..." button.

- **Edit** changes the rule in place. On Windows the rule is picked by its own Name, so two rules with one display name can be
  changed separately. On Linux the agent changes it only if it is still the rule that was listed.
- **Duplicate** opens the form with the rule copied. **Enable** and **Disable** (Windows), and **Delete** or **Remove**, are in
  the same menu.
- A rule the form cannot show says why in the menu and offers a copy only. These are rules that Group Policy owns,
  Windows' own rules and Core Networking rules (Windows), and rules with text the form cannot read, such as sets of ports,
  rate limits, connection states or log statements (Linux).

## Adding and changing a rule

Every field is a drop-down or a field with choices. The lists come from the computer itself.

- **Windows:** the program (installed programs, then the executables in their folder, or **Browse on this computer**), the
  service, the network adapter, the interface type, the protocol, the ICMP type, the ports and addresses (with Windows'
  own keywords such as `LocalSubnet` or `RPC`), the profiles, the action, the direction and edge traversal. Apps from the
  Microsoft Store are not listed.
- **Linux:** the action (and `limit` on ufw), the direction, IPv4 or IPv6, the protocol (including ICMP), the port, the
  address, the network interface, the firewalld zone, and the firewalld service or ufw profile. A field shows only where the
  firewall in use has it.

**Add from the library** fills the form with a well-known service: HTTP, HTTPS, SSH, Remote Desktop, DNS, a domain controller and
so on. An entry with several rules (a domain controller) adds them all.

**SSH and Remote Desktop use the computer's own ports.** The library's SSH and Remote Desktop entries are for the ports the
computer says it uses, read from its sshd or its registry. Until the computer has reported them the entries are grey and say
"port not reported yet". EasyRMM never offers 22 or 3389 as a guess. Read the firewall again (Linux), or open the form again (Windows), to refresh them.

## Keep or revert

Before a risky change, the computer arms a revert. If nobody keeps the change, the computer puts it back by itself at the
deadline, even when the agent has stopped. A banner at the top of the tab counts down.

- **A change to a rule EasyRMM did not add** (a rule you or someone else made before) is held for 3 minutes. When the computer
  can still reach EasyRMM afterwards, EasyRMM keeps the change by itself; the banner says so. When it cannot, the change goes back.
- **Removing the extra rules a template does not hold** (the Template card) waits for you: test your sign-in from where you
  usually connect, then press **Keep the change** in the banner, or **Revert now**.
- Only one change can wait on a computer. Another write on it, and the Hardening tab's apply and undo, are refused with
  "revert pending" until the change is kept or put back.

## Changing or removing a rule on Linux

A replace or a removal needs a second factor and the computer's name typed. The agent refuses a change that would cut the
computer off from EasyRMM or lock out SSH, and says which rule it needed.

## What is refused, and why

- Group Policy and Windows' own rules, and Core Networking rules: change them where they come from.
- Outbound rules EasyRMM did not add (Windows): read-only for now.
- Turning off or deleting an inbound allow rule while someone is connected through its ports (Windows), unless you tick that
  it is fine.
- A rule that would cut the computer off from EasyRMM, or from SSH.
- A change while another change waits on the computer.

The wizard for the inbound policy of a whole computer, and raw text editing of rules, come in later releases.
