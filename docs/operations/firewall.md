# Firewall rules in the console

Open a computer, then its **Firewall** tab. This page covers the rules (adding, changing and removing them) and the policy
wizard (one inbound policy for the whole computer), on Windows and on Linux. Decisions are in [ADR-0089](../architecture/adr/0089-windows-firewall-management.md),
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

- **A change to a rule EasyRMM did not add** (a rule you or someone else made before) is held for 3 minutes, on Windows and on
  Linux. On Windows this covers editing, turning on or off, and deleting it. When the computer can still reach EasyRMM
  afterwards, EasyRMM keeps the change by itself; the banner says so. When it cannot, the change goes back.
- **Removing the extra rules a template does not hold** (the Template card) waits for you: test your sign-in from where you
  usually connect, then press **Keep the change** in the banner, or **Revert now**.
- **The policy wizard** (below) waits for you in the same way.
- Only one change can wait on a computer. Another write on it, and the Hardening tab's apply and undo, are refused with
  "revert pending" until the change is kept or put back.

## Changing or removing a rule on Linux

A replace or a removal needs a second factor and the computer's name typed. The agent refuses a change that would cut the
computer off from EasyRMM or lock out SSH, and says which rule it needed.

## What is refused, and why

- Group Policy and Windows' own rules, and Core Networking rules: change them where they come from.
- Turning off or deleting an inbound allow rule while someone is connected through its ports (Windows), unless you tick that
  it is fine.
- A rule that would cut the computer off from EasyRMM, or from SSH.
- A change while another change waits on the computer.

Raw text editing of rules comes in a later release.

## The policy wizard

**Policy wizard**, on the Firewall tab, sets the inbound policy of the whole computer in one go: new inbound connections are
blocked, and only what you choose is allowed. It needs `device.harden`. It works on Windows (the Windows Firewall) and on Linux
(nftables, iptables, firewalld and ufw). The wizard never turns ufw on, and it does not touch outbound or forwarded traffic.

**The steps**

1. **Policy.** Block is the default inbound action, and return traffic stays allowed. On Windows you choose the network
   profiles. You choose how ping is answered, and the window (5 to 30 minutes) after which the change goes back by itself.
2. **Services.** Tick what the computer must serve, from the library, and say who may connect: anyone, the local network, the
   management networks, or addresses you type. SSH (or Remote Desktop) is on the computer's own port, never a guessed 22 or 3389;
   it stays grey until the computer has reported it. What the computer listens on now is ticked from its last preview. Extra
   ports can be added.
3. **Networks.** The management networks and addresses are **always allowed in full**. Your own address is offered as a chip.
   A computer that hosts virtual networks needs your tick before their DHCP and DNS access is turned off.
4. **Existing rules.** Allow rules that are already there are **kept**. Each one can be turned off with its own tick, and it is
   never deleted. Rules the wizard cannot read are listed, and you tick each one to confirm. Group Policy rules, Windows' own and
   Core Networking rules, EasyRMM's own rules, the rules of the EasyRMM agents, the rules of a role the computer runs (a domain
   controller, DNS, DHCP, a certificate authority, Hyper-V, file shares) and a rule an open session uses are shown but cannot be
   turned off.
5. **Review.** What will change, and which services will stop being reachable, in plain words. A preview changes nothing.

**Safety**

- **The computer arms the way back first.** A scheduled task on the computer puts the old state back at the deadline, even if the
  agent has stopped or the computer restarts. The change is made only after the computer has proved that task can run. Allow rules
  go in before the block, and a self-check follows (the rules are there, the block is on, every open sign-in is still allowed). If
  anything is wrong the computer puts everything back at once.
- **Nothing is applied without** a fresh preview, a second factor, and the computer's name typed. The wizard refuses to apply if it
  would cut an open session, if no way in is left, or if the computer says it cannot put the change back.
- **Keep or revert.** After applying, test your sign-in from where you usually connect, then press **Keep the change** in the
  banner, or **Revert now**. A countdown shows the time left. At the deadline the computer puts the change back by itself, **within
  a minute after the deadline** (20 to 25 seconds in tests). Until the change is kept or put back,
  nothing else can be changed on the computer.
- **Take it away.** While a kept policy is in place, the wizard shows **Take the policy away** (the computer's name typed,
  second factor). It removes the rules the policy added and turns back what it changed, as far as that is still as the policy
  left it. It is a change like any other: it goes back by itself unless you keep it.

**What differs by system**

- **Windows.** The rules are named `EasyRMM-P-<operation>-NN`, in the group "EasyRMM policy", for every profile. The default for
  the chosen profiles becomes Block. The computer's firewall stores each change at once, so the way back is what undoes it.
- **Linux.** nftables gets EasyRMM's own table. iptables gets its allows at the top of INPUT and two drops at the end; they are
  saved to the rules files only when you keep the change. firewalld only adds (ports, rich rules, management networks as sources
  of the trusted zone). ufw gets tagged rules and `default deny incoming`. ufw writes its files at once, so an un-kept change is
  taken out of them again by the revert.
- **The block on Linux lets TCP packets that do not start a connection through.** The wizard drops only TCP packets that start a
  connection (SYN), plus new UDP, rather than every packet whose connection is new. On a computer that did not track
  connections before, a session that was open before the change has no tracking entry, and dropping "new" packets would cut it.
  A packet that does not start a connection opens nothing, so no door is left open. A UDP exchange that started just before the
  change may have to repeat.
